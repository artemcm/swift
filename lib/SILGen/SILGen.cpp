//===--- SILGen.cpp - Implements Lowering of ASTs -> SIL ------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2020 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#define DEBUG_TYPE "silgen"

#include "ManagedValue.h"
#include "RValue.h"
#include "SILGenFunction.h"
#include "SILGenFunctionBuilder.h"
#include "swift/AST/ClangModuleLoader.h"
#include "swift/AST/ConformanceLookup.h"
#include "swift/AST/Decl.h"
#include "swift/AST/DiagnosticConsumer.h"
#include "swift/AST/DiagnosticsFrontend.h"
#include "swift/AST/DiagnosticsSIL.h"
#include "swift/AST/Evaluator.h"
#include "swift/AST/GenericEnvironment.h"
#include "swift/AST/Initializer.h"
#include "swift/AST/NameLookup.h"
#include "swift/AST/NameLookupRequests.h"
#include "swift/AST/ParameterList.h"
#include "swift/AST/PrettyStackTrace.h"
#include "swift/AST/PropertyWrappers.h"
#include "swift/AST/ProtocolConformance.h"
#include "swift/AST/ResilienceExpansion.h"
#include "swift/AST/SILGenRequests.h"
#include "swift/AST/SourceFile.h"
#include "swift/AST/TypeCheckRequests.h"
#include "swift/Basic/Defer.h"
#include "swift/Basic/Assertions.h"
#include "swift/Basic/Statistic.h"
#include "swift/ClangImporter/ClangModule.h"
#include "swift/Frontend/Frontend.h"
#include "swift/SIL/PrettyStackTrace.h"
#include "swift/SIL/SILArgument.h"
#include "swift/SIL/SILDebugScope.h"
#include "swift/SIL/SILProfiler.h"
#include "swift/SILOptimizer/PassManager/PassManager.h"
#include "swift/SILOptimizer/PassManager/PassPipeline.h"
#include "swift/Serialization/SerializedModuleLoader.h"
#include "swift/Serialization/SerializedSILLoader.h"
#include "swift/Subsystems.h"
#include "llvm/ProfileData/InstrProfReader.h"
#include "llvm/Support/Debug.h"
using namespace swift;
using namespace Lowering;

llvm::cl::list<std::string> PrintFunctionAST(
    "print-function-ast", llvm::cl::CommaSeparated,
    llvm::cl::desc("Only print out the ast for this function"));

static llvm::cl::opt<bool> SILGenOnDemandEmission(
    "sil-on-demand-emission", llvm::cl::init(false),
    llvm::cl::desc("Use request-based on-demand emission instead of "
                   "emitSourceFile (for testing the on-demand SILGen path)"));

static llvm::cl::opt<std::string> SILGenOnDemandRoot(
    "sil-on-demand-root", llvm::cl::init(""),
    llvm::cl::value_desc("line[:col] or name"),
    llvm::cl::desc("With -sil-on-demand-emission, lower only the function "
                   "at this position of the file, or the top-level function "
                   "with this name, with its closures and local functions"));

bool swift::isSILOnDemandRootSelected() {
  return SILGenOnDemandEmission && !SILGenOnDemandRoot.empty();
}

//===----------------------------------------------------------------------===//
// SILGenModule Class implementation
//===----------------------------------------------------------------------===//

bool SILGenModule::isEmittingOnDemand() const {
  return emittingOnDemand;
}

void SILGenModule::canonicalizeOnDemand(SILDeclRef ref) {
  if (!isEmittingOnDemand())
    return;
  auto &evaluator = getASTContext().evaluator;
  (void)evaluateOrFatal(evaluator, SILFunctionBodyRequest{ref});
  if (deferCanonicalization) {
    deferredCanonicalRefs.push_back(ref);
    return;
  }
  (void)evaluateOrDefault(evaluator, CanonicalSILFunctionRequest{ref}, nullptr);
}

void SILGenModule::canonicalizeSynthesizedOnDemand(SILFunction *thunk) {
  if (!isEmittingOnDemand())
    return;
  if (deferCanonicalization) {
    deferredSynthesizedFunctions.push_back(thunk);
    return;
  }
  (void)evaluateOrDefault(getASTContext().evaluator,
                          CanonicalSynthesizedFunctionRequest{thunk}, nullptr);
}

void SILGenModule::canonicalizeDeferredFunctions() {
  deferCanonicalization = false;
  auto deferredRefs = std::move(deferredCanonicalRefs);
  deferredCanonicalRefs.clear();
  auto deferredSynth = std::move(deferredSynthesizedFunctions);
  deferredSynthesizedFunctions.clear();
  auto &evaluator = getASTContext().evaluator;
  for (auto ref : deferredRefs)
    (void)evaluateOrDefault(evaluator, CanonicalSILFunctionRequest{ref},
                            nullptr);
  for (auto *thunk : deferredSynth)
    canonicalizeSynthesizedOnDemand(thunk);
}

// A table's entries use more conformances (useConformance), and the linker
// requires a lazily synthesized conformance's table to exist before it links
// code that references it. So drain the queue first, then canonicalize every
// deferred function (those the seeder made too), until canonicalizing queues
// no more.
void SILGenModule::emitPendingConformancesOnDemand() {
  do {
    deferCanonicalization = true;
    emitPendingConformances();
    canonicalizeDeferredFunctions();
  } while (!pendingConformances.empty() || !deferredCanonicalRefs.empty() ||
           !deferredSynthesizedFunctions.empty());
}

void SILGenModule::emitPendingConformances() {
  while (!pendingConformances.empty()) {
    (void)getWitnessTable(pendingConformances.front());
    pendingConformances.pop_front();
  }
}

SILGenModule::SILGenModule(SILModule &M, ModuleDecl *SM)
    : M(M), Types(M.Types), SwiftModule(SM),
      FileIDsByFilePath(SM->computeFileIDMap(/*shouldDiagnose=*/true)) {
  const SILOptions &Opts = M.getOptions();
  if (!Opts.UseProfile.empty()) {
    auto FS = M.getASTContext().SourceMgr.getFileSystem();
    auto ReaderOrErr =
        llvm::IndexedInstrProfReader::create(Opts.UseProfile, *FS);
    if (auto E = ReaderOrErr.takeError()) {
      diagnose(SourceLoc(), diag::profile_read_error, Opts.UseProfile,
               llvm::toString(std::move(E)));
    } else {
      M.setPGOReader(std::move(ReaderOrErr.get()));
    }
  }
}

SILGenModule::~SILGenModule() {

  // Update the linkage of external private functions to public_external,
  // because there is no private_external linkage. External private functions
  // can occur in the following cases:
  //
  // * private class methods which are referenced from the vtable of a derived
  //   class  in a different file/module. Such private methods are always
  //   generated with public linkage in the other file/module.
  //
  // * in lldb: lldb can access private declarations in other files/modules
  //
  // * private functions with a @_silgen_name attribute but without a body
  //
  // * when compiling with -disable-access-control
  //
  for (SILFunction &f : M.getFunctionList()) {
    if (f.getLinkage() == SILLinkage::Private && f.isExternalDeclaration())
      f.setLinkage(SILLinkage::PublicExternal);
  }

  // Skip verification if a lazy typechecking error occurred.
  auto &ctx = getASTContext();
  if (ctx.TypeCheckerOpts.EnableLazyTypecheck && ctx.hadError())
    return;

  M.verifyIncompleteOSSA();
}

static SILDeclRef getBridgingFn(std::optional<SILDeclRef> &cacheSlot,
                                SILGenModule &SGM, Identifier moduleName,
                                StringRef functionName,
                                std::initializer_list<Type> inputTypes,
                                Type outputType) {
  if (!cacheSlot) {
    ASTContext &ctx = SGM.M.getASTContext();
    ModuleDecl *mod = ctx.getLoadedModule(moduleName);
    if (!mod) {
      SGM.diagnose(SourceLoc(), diag::bridging_module_missing,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }

    SmallVector<ValueDecl *, 2> decls;
    mod->lookupValue(ctx.getIdentifier(functionName),
                     NLKind::QualifiedLookup, decls);
    if (decls.empty()) {
      SGM.diagnose(SourceLoc(), diag::bridging_function_missing,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }
    if (decls.size() != 1) {
      SGM.diagnose(SourceLoc(), diag::bridging_function_overloaded,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }

    auto *fd = dyn_cast<FuncDecl>(decls.front());
    if (!fd) {
      SGM.diagnose(SourceLoc(), diag::bridging_function_not_function,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }

    // Check that the function takes the expected arguments and returns the
    // expected result type.
    SILDeclRef c(fd);
    auto funcTy =
        SGM.Types.getConstantFunctionType(TypeExpansionContext::minimal(), c);
    // No function body in scope; this only validates the bridging function's
    // ABI shape, so use the build-mode default conventions.
    SILFunctionConventions fnConv(
        funcTy, SILAddressConventions::forRawSIL(SGM.M));

    auto toSILType = [&SGM](Type ty) {
      return SGM.Types.getLoweredType(ty, TypeExpansionContext::minimal());
    };

    if (fnConv.hasIndirectSILResults() ||
        funcTy->getNumParameters() != inputTypes.size() ||
        !std::equal(
            fnConv.getParameterSILTypes(TypeExpansionContext::minimal())
                .begin(),
            fnConv.getParameterSILTypes(TypeExpansionContext::minimal()).end(),
            makeTransformIterator(inputTypes.begin(), toSILType))) {
      SGM.diagnose(fd->getLoc(), diag::bridging_function_not_correct_type,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }

    if (fnConv.getSingleSILResultType(TypeExpansionContext::minimal()) !=
        toSILType(outputType)) {
      SGM.diagnose(fd->getLoc(), diag::bridging_function_not_correct_type,
                   moduleName.str(), functionName);
      llvm::report_fatal_error("unable to set up the ObjC bridge!");
    }

    cacheSlot = c;
  }

  LLVM_DEBUG(llvm::dbgs() << "bridging function "
                          << moduleName << '.' << functionName
                          << " mapped to ";
             cacheSlot->print(llvm::dbgs()));

  return *cacheSlot;
}

#define REQUIRED(X) Types.get##X##Type()
#define OPTIONAL(X) OptionalType::get(Types.get##X##Type())
#define EXISTENTIAL(X) getASTContext().get##X##ExistentialType()

#define GET_BRIDGING_FN(Module, FromKind, FromTy, ToKind, ToTy) \
  SILDeclRef SILGenModule::get##FromTy##To##ToTy##Fn() { \
    return getBridgingFn(FromTy##To##ToTy##Fn, *this, \
                         getASTContext().Id_##Module, \
                         "_convert" #FromTy "To" #ToTy, \
                         { FromKind(FromTy) }, \
                         ToKind(ToTy)); \
  }

GET_BRIDGING_FN(Darwin, REQUIRED, Bool, REQUIRED, DarwinBoolean)
GET_BRIDGING_FN(Darwin, REQUIRED, DarwinBoolean, REQUIRED, Bool)
GET_BRIDGING_FN(ObjectiveC, REQUIRED, Bool, REQUIRED, ObjCBool)
GET_BRIDGING_FN(ObjectiveC, REQUIRED, ObjCBool, REQUIRED, Bool)
GET_BRIDGING_FN(Foundation, OPTIONAL, NSError, EXISTENTIAL, Error)
GET_BRIDGING_FN(Foundation, EXISTENTIAL, Error, REQUIRED, NSError)
GET_BRIDGING_FN(WinSDK, REQUIRED, Bool, REQUIRED, WindowsBool)
GET_BRIDGING_FN(WinSDK, REQUIRED, WindowsBool, REQUIRED, Bool)

#undef GET_BRIDGING_FN
#undef REQUIRED
#undef OPTIONAL

static FuncDecl *diagnoseMissingIntrinsic(SILGenModule &sgm,
                                          SILLocation loc,
                                          const char *name) {
  sgm.diagnose(loc, diag::bridging_function_missing,
               sgm.getASTContext().StdlibModuleName.str(), name);
  return nullptr;
}

#define FUNC_DECL(NAME, ID)                             \
  FuncDecl *SILGenModule::get##NAME(SILLocation loc) {  \
    if (auto fn = getASTContext().get##NAME())          \
      return fn;                                        \
    return diagnoseMissingIntrinsic(*this, loc, ID);    \
  }
#include "swift/AST/KnownDecls.def"

#define KNOWN_SDK_FUNC_DECL(MODULE, NAME, ID)                                  \
  FuncDecl *SILGenModule::get##NAME(SILLocation loc) {                         \
    if (getASTContext().getLoadedModule(getASTContext().Id_##MODULE)) {        \
      if (auto fn = getASTContext().get##NAME())                               \
        return fn;                                                             \
    }                                                                          \
    return diagnoseMissingIntrinsic(*this, loc, ID);                           \
  }
#include "swift/AST/KnownSDKDecls.def"

ProtocolDecl *SILGenModule::getObjectiveCBridgeable(SILLocation loc) {
  if (ObjectiveCBridgeable)
    return *ObjectiveCBridgeable;

  // Find the _ObjectiveCBridgeable protocol.
  auto &ctx = getASTContext();
  auto proto = ctx.getProtocol(KnownProtocolKind::ObjectiveCBridgeable);
  if (!proto)
    diagnose(loc, diag::bridging_objcbridgeable_missing);

  ObjectiveCBridgeable = proto;
  return proto;
}

FuncDecl *SILGenModule::getBridgeToObjectiveCRequirement(SILLocation loc) {
  if (BridgeToObjectiveCRequirement)
    return *BridgeToObjectiveCRequirement;

  // Find the _ObjectiveCBridgeable protocol.
  auto proto = getObjectiveCBridgeable(loc);
  if (!proto) {
    BridgeToObjectiveCRequirement = nullptr;
    return nullptr;
  }

  // Look for _bridgeToObjectiveC().
  auto &ctx = getASTContext();
  DeclName name(ctx, ctx.Id_bridgeToObjectiveC, llvm::ArrayRef<Identifier>());
  auto *found = dyn_cast_or_null<FuncDecl>(
    proto->getSingleRequirement(name));

  if (!found)
    diagnose(loc, diag::bridging_objcbridgeable_broken, name);

  BridgeToObjectiveCRequirement = found;
  return found;
}

FuncDecl *SILGenModule::getUnconditionallyBridgeFromObjectiveCRequirement(
    SILLocation loc) {
  if (UnconditionallyBridgeFromObjectiveCRequirement)
    return *UnconditionallyBridgeFromObjectiveCRequirement;

  // Find the _ObjectiveCBridgeable protocol.
  auto proto = getObjectiveCBridgeable(loc);
  if (!proto) {
    UnconditionallyBridgeFromObjectiveCRequirement = nullptr;
    return nullptr;
  }

  // Look for _bridgeToObjectiveC().
  auto &ctx = getASTContext();
  DeclName name(ctx, ctx.getIdentifier("_unconditionallyBridgeFromObjectiveC"),
                llvm::ArrayRef(Identifier()));
  auto *found = dyn_cast_or_null<FuncDecl>(
    proto->getSingleRequirement(name));

  if (!found)
    diagnose(loc, diag::bridging_objcbridgeable_broken, name);

  UnconditionallyBridgeFromObjectiveCRequirement = found;
  return found;
}

AssociatedTypeDecl *
SILGenModule::getBridgedObjectiveCTypeRequirement(SILLocation loc) {
  if (BridgedObjectiveCType)
    return *BridgedObjectiveCType;

  // Find the _ObjectiveCBridgeable protocol.
  auto proto = getObjectiveCBridgeable(loc);
  if (!proto) {
    BridgeToObjectiveCRequirement = nullptr;
    return nullptr;
  }

  // Look for _bridgeToObjectiveC().
  auto &ctx = getASTContext();
  auto *found = proto->getAssociatedType(ctx.Id_ObjectiveCType);
  if (!found)
    diagnose(loc, diag::bridging_objcbridgeable_broken, ctx.Id_ObjectiveCType);

  BridgedObjectiveCType = found;
  return found;
}

ProtocolConformance *
SILGenModule::getConformanceToObjectiveCBridgeable(SILLocation loc, Type type) {
  auto proto = getObjectiveCBridgeable(loc);
  if (!proto) return nullptr;

  // Find the conformance to _ObjectiveCBridgeable.
  auto result = lookupConformance(type, proto);
  if (result.isInvalid())
    return nullptr;

  return result.getConcrete();
}

ProtocolDecl *SILGenModule::getBridgedStoredNSError(SILLocation loc) {
  if (BridgedStoredNSError)
    return *BridgedStoredNSError;

  // Find the _BridgedStoredNSError protocol.
  auto &ctx = getASTContext();
  auto proto = ctx.getProtocol(KnownProtocolKind::BridgedStoredNSError);
  BridgedStoredNSError = proto;
  return proto;
}

VarDecl *SILGenModule::getNSErrorRequirement(SILLocation loc) {
  if (NSErrorRequirement)
    return *NSErrorRequirement;

  // Find the _BridgedStoredNSError protocol.
  auto proto = getBridgedStoredNSError(loc);
  if (!proto) {
    NSErrorRequirement = nullptr;
    return nullptr;
  }

  // Look for _nsError.
  auto &ctx = getASTContext();
  auto *found = dyn_cast_or_null<VarDecl>(
      proto->getSingleRequirement(ctx.Id_nsError));

  NSErrorRequirement = found;
  return found;
}

ProtocolConformanceRef
SILGenModule::getConformanceToBridgedStoredNSError(SILLocation loc, Type type) {
  auto proto = getBridgedStoredNSError(loc);
  if (!proto)
    return ProtocolConformanceRef::forInvalid();

  // Find the conformance to _BridgedStoredNSError.
  return lookupConformance(type, proto);
}

static FuncDecl *lookupConcurrencyIntrinsic(ASTContext &C, StringRef name) {
  auto *module = C.getLoadedModule(C.Id_Concurrency);
  if (!module)
    return nullptr;

  return evaluateOrDefault(
      C.evaluator, LookupIntrinsicRequest{module, C.getIdentifier(name)},
      /*default=*/nullptr);
}

FuncDecl *SILGenModule::getAsyncLetGet() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_asyncLet_get");
}

FuncDecl *SILGenModule::getAsyncLetGetThrowing() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_asyncLet_get_throwing");
}

FuncDecl *SILGenModule::getTaskFutureGet() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_taskFutureGet");
}

FuncDecl *SILGenModule::getTaskFutureGetThrowing() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_taskFutureGetThrowing");
}

FuncDecl *SILGenModule::getResumeUnsafeContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_resumeUnsafeContinuation");
}
FuncDecl *SILGenModule::getResumeUnsafeThrowingContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_resumeUnsafeThrowingContinuation");
}
FuncDecl *SILGenModule::getResumeUnsafeThrowingContinuationWithError() {
  return lookupConcurrencyIntrinsic(
      getASTContext(), "_resumeUnsafeThrowingContinuationWithError");
}
FuncDecl *SILGenModule::getRunTaskForBridgedAsyncMethod() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_runTaskForBridgedAsyncMethod");
}
FuncDecl *SILGenModule::getRunTaskImmediateForBridgedAsyncMethod() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_runTaskImmediateForBridgedAsyncMethod");
}
FuncDecl *SILGenModule::getCheckExpectedExecutor() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_checkExpectedExecutor");
}

FuncDecl *SILGenModule::getCreateCheckedContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_createCheckedContinuation");
}
FuncDecl *SILGenModule::getCreateCheckedThrowingContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_createCheckedThrowingContinuation");
}
FuncDecl *SILGenModule::getResumeCheckedContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_resumeCheckedContinuation");
}
FuncDecl *SILGenModule::getResumeCheckedThrowingContinuation() {
  return lookupConcurrencyIntrinsic(getASTContext(),
                                    "_resumeCheckedThrowingContinuation");
}
FuncDecl *SILGenModule::getResumeCheckedThrowingContinuationWithError() {
  return lookupConcurrencyIntrinsic(
      getASTContext(), "_resumeCheckedThrowingContinuationWithError");
}

FuncDecl *SILGenModule::getAsyncMainDrainQueue() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_asyncMainDrainQueue");
}

FuncDecl *SILGenModule::getSwiftJobRun() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_swiftJobRun");
}

FuncDecl *SILGenModule::getDeinitOnExecutor() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_deinitOnExecutor");
}

FuncDecl *SILGenModule::getDeinitOnExecutorMainActorBackDeploy() {
  auto found = lookupConcurrencyIntrinsic(getASTContext(),
                                          "_deinitOnExecutorMainActorBackDeploy");
  if (found)
    return found;

  return getDeinitOnExecutor();
}

FuncDecl *SILGenModule::getCreateExecutors() {
  return lookupConcurrencyIntrinsic(getASTContext(), "_createExecutors");
}

static FuncDecl *lookupCExit(ASTContext &C, ModuleDecl *module) {
  auto *exitFunction = evaluateOrDefault(
      C.evaluator, LookupIntrinsicRequest{module, C.getIdentifier("exit")},
      /*default=*/nullptr);
  // The caller uses the foreign entry point of exit(). A Swift function named
  // exit() is therefore not usable.
  if (!exitFunction || !exitFunction->hasClangNode())
    return nullptr;
  auto *params = exitFunction->getParameters();
  ASSERT(params->size() == 1 &&
         params->get(0)->getInterfaceType()->isEqual(C.getInt32Type()) &&
         exitFunction->getResultInterfaceType()->isNever() &&
         "exit() must have type (Int32) -> Never");
  return exitFunction;
}

FuncDecl *SILGenModule::getExit() {
  ASTContext &C = getASTContext();

  // Try the most likely modules.
  Identifier mostLikelyIdentifier;
  const llvm::Triple &triple = C.LangOpts.Target;
  if (triple.isOSDarwin()) {
    mostLikelyIdentifier = C.getIdentifier("Darwin");
  } else if (triple.isOSWASI()) {
    mostLikelyIdentifier = C.getIdentifier("SwiftWASILibc");
  } else if (triple.isOSEmscripten()) {
    mostLikelyIdentifier = C.getIdentifier("SwiftEmscriptenLibc");
  } else if (triple.isWindowsMSVCEnvironment()) {
    mostLikelyIdentifier = C.getIdentifier("ucrt");
  } else if (triple.isAndroid()) {
    mostLikelyIdentifier = C.getIdentifier("SwiftAndroid");
  } else if (triple.isMusl()) {
    mostLikelyIdentifier = C.getIdentifier("SwiftMusl");
  } else {
    mostLikelyIdentifier = C.getIdentifier("SwiftGlibc");
  }
  ModuleDecl *exitModule = C.getModuleByIdentifier(mostLikelyIdentifier);
  FuncDecl *exitFunction = nullptr;
  if (exitModule)
    exitFunction = lookupCExit(C, exitModule);

  if (!exitFunction) {
    // No go, look for it in any loaded module. Several of the internal
    // Swift modules or swift-corelibs modules may have absorbed <stdlib.h>
    // when buliding without fully specified clang modules in the OS/SDK.
    for (const auto &loadedModuleVector : C.getLoadedModules()) {
      if (loadedModuleVector.first == mostLikelyIdentifier) {
        continue;
      }

      ModuleDecl *loadedModule = loadedModuleVector.second;
      if (loadedModule)
        exitFunction = lookupCExit(C, loadedModule);
      if (exitFunction) {
        break;
      }
    }
  }

  return exitFunction;
}

Type SILGenModule::getConfiguredExecutorFactory() {
  auto &ctx = getASTContext();

  // First look in the @main struct, if any
  ModuleDecl *mainModule = ctx.MainModule;
  NominalTypeDecl *mainType
    = mainModule ? mainModule->getMainTypeDecl() : nullptr;
  if (mainType) {
    SmallVector<ValueDecl *, 1> decls;
    auto identifier = ctx.getIdentifier("DefaultExecutorFactory");
    mainType->lookupQualified(mainType,
                              DeclNameRef(identifier),
                              SourceLoc(),
                              {NLFlags::RemoveNonVisible,
                               NLFlags::RemoveOverridden,
                               NLFlags::OnlyTypes,
                               NLFlags::RemoveAssociatedTypes,
                               NLFlags::ProtocolMembers},
                              decls);
    for (auto decl : decls) {
      auto *genericDecl = cast<GenericTypeDecl>(decl);

      // Skip generic declarations.
      if (genericDecl->isGenericOrUnboundTypeAlias())
        continue;

      return genericDecl->getDeclaredInterfaceType();
    }
  }

  // Failing that, look at the top level
  Type factory = ctx.getNamedSwiftType(ctx.MainModule, "DefaultExecutorFactory");

  // If we don't find it, fall back to _Concurrency.PlatformExecutorFactory
  if (!factory)
    factory = getDefaultExecutorFactory();

  return factory;
}

Type SILGenModule::getDefaultExecutorFactory() {
  auto &ctx = getASTContext();

  ModuleDecl *module = ctx.getModuleByIdentifier(ctx.Id_Concurrency);
  if (!module)
    return Type();

  return ctx.getNamedSwiftType(module, "DefaultExecutorFactory");
}

ProtocolConformance *SILGenModule::getNSErrorConformanceToError() {
  if (NSErrorConformanceToError)
    return *NSErrorConformanceToError;

  auto &ctx = getASTContext();
  auto nsErrorTy = ctx.getNSErrorType();
  if (!nsErrorTy) {
    NSErrorConformanceToError = nullptr;
    return nullptr;
  }

  auto error = ctx.getErrorDecl();
  if (!error) {
    NSErrorConformanceToError = nullptr;
    return nullptr;
  }

  auto conformance = lookupConformance(nsErrorTy, cast<ProtocolDecl>(error));

  if (conformance.isConcrete())
    NSErrorConformanceToError = conformance.getConcrete();
  else
    NSErrorConformanceToError = nullptr;
  return *NSErrorConformanceToError;
}

SILFunction *
SILGenModule::getKeyPathProjectionCoroutine(bool isReadAccess,
                                            KeyPathTypeKind typeKind) {
  bool isBaseInout;
  bool isResultInout;
  StringRef functionName;
  NominalTypeDecl *keyPathDecl;
  if (isReadAccess) {
    assert(typeKind == KPTK_KeyPath ||
           typeKind == KPTK_WritableKeyPath ||
           typeKind == KPTK_ReferenceWritableKeyPath);
    functionName = "swift_readAtKeyPath";
    isBaseInout = false;
    isResultInout = false;
    keyPathDecl = getASTContext().getKeyPathDecl();
  } else if (typeKind == KPTK_WritableKeyPath) {
    functionName = "swift_modifyAtWritableKeyPath";
    isBaseInout = true;
    isResultInout = true;
    keyPathDecl = getASTContext().getWritableKeyPathDecl();
  } else if (typeKind == KPTK_ReferenceWritableKeyPath) {
    functionName = "swift_modifyAtReferenceWritableKeyPath";
    isBaseInout = false;
    isResultInout = true;
    keyPathDecl = getASTContext().getReferenceWritableKeyPathDecl();
  } else {
    llvm_unreachable("bad combination");
  }

  auto fn = M.lookUpFunction(functionName);
  if (fn) return fn;

  // In embedded Swift the projection entry points are provided by
  // `_read`/`_modify` accessors on `KeyPath`/`WritableKeyPath`/
  // `ReferenceWritableKeyPath` (see KeyPath.swift).  Those accessors are
  // class methods, so we must (a) emit our external declaration with
  // `@convention(method)` so the SIL deserializer accepts the accessor as the
  // body, and (b) pass `Root` as `@in_guaranteed` even for the writable
  // modify variant since Swift subscripts cannot take `inout` parameters.
  //
  // In non-embedded Swift the entry points are thin coroutines implemented in
  // the C++ runtime (see stdlib/public/runtime/KeyPaths.cpp) whose ABI is
  // fixed, so we keep `@convention(thin)` and the original base convention.
  bool isEmbedded = getASTContext().LangOpts.hasFeature(Feature::Embedded);
  if (isEmbedded && typeKind == KPTK_WritableKeyPath && !isReadAccess) {
    isBaseInout = false;
  }

  auto sig = keyPathDecl->getGenericSignature().getCanonicalSignature();
  auto rootType = sig.getGenericParams()[0]->getCanonicalType();
  auto valueType = sig.getGenericParams()[1]->getCanonicalType();

  auto keyPathTy = NominalType::get(keyPathDecl, Type(),
                                    {rootType, valueType}, getASTContext())
    ->getCanonicalType();

  // (@in_guaranteed/@inout Root, @guaranteed KeyPath<Root, Value>)
  SILParameterInfo params[] = {
    { rootType,
      isBaseInout ? ParameterConvention::Indirect_Inout
                  : ParameterConvention::Indirect_In_Guaranteed },
    { keyPathTy, ParameterConvention::Direct_Guaranteed },
  };

  // -> @yields @in_guaranteed/@inout Value
  SILYieldInfo yields[] = {
    { valueType,
      isResultInout ? ParameterConvention::Indirect_Inout
                    : ParameterConvention::Indirect_In_Guaranteed },
  };

  auto extInfo =
      isEmbedded
          ? SILFunctionType::ExtInfo::getThin().withRepresentation(
                SILFunctionTypeRepresentation::Method)
          : SILFunctionType::ExtInfo::getThin();

  auto functionTy = SILFunctionType::get(sig, extInfo,
                                         SILCoroutineKind::YieldOnce,
                                         ParameterConvention::Direct_Unowned,
                                         params,
                                         yields,
                                         /*results*/ {},
                                         /*error result*/ {},
                                         SubstitutionMap(),
                                         SubstitutionMap(),
                                         getASTContext());

  auto env = sig.getGenericEnvironment();

  SILGenFunctionBuilder builder(*this);
  fn = builder.createFunction(SILLinkage::PublicExternal, functionName,
                              functionTy, ActorIsolation::forUnspecified(), env,
                              /*location*/ std::nullopt, IsNotBare,
                              IsNotTransparent, IsNotSerialized, IsNotDynamic,
                              IsNotDistributed, IsNotRuntimeAccessible);

  return fn;
}

SILFunction *SILGenModule::getEmittedFunction(SILDeclRef constant,
                                              ForDefinition_t forDefinition) {
  auto found = emittedFunctions.find(constant);
  if (found != emittedFunctions.end()) {
    SILFunction *F = found->second;
    if (forDefinition) {
      // In all the cases where getConstantLinkage returns something
      // different for ForDefinition, it returns an available-externally
      // linkage.
      if (isAvailableExternally(F->getLinkage())) {
        F->setLinkage(constant.getLinkage(ForDefinition));
      }
    }
    return F;
  }

  return nullptr;
}

static SILFunction *getFunctionToInsertAfter(SILGenModule &SGM,
                                             SILDeclRef insertAfter) {
  // If the decl ref was emitted, emit after its function.
  while (insertAfter) {
    auto found = SGM.emittedFunctions.find(insertAfter);
    if (found != SGM.emittedFunctions.end()) {
      return found->second;
    }

    // Otherwise, try to insert after the function we would be transitively
    // be inserted after.
    auto foundDelayed = SGM.delayedFunctions.find(insertAfter);
    if (foundDelayed != SGM.delayedFunctions.end()) {
      insertAfter = foundDelayed->second;
    } else {
      break;
    }
  }

  // If the decl ref is nil, just insert at the beginning.
  return nullptr;
}

static bool shouldEmitFunctionBody(const AbstractFunctionDecl *AFD) {
  if (!AFD->hasBody())
    return false;

  if (AFD->isBodySkipped())
    return false;

  auto &ctx = AFD->getASTContext();
  if (ctx.TypeCheckerOpts.EnableLazyTypecheck || AFD->isInMacroExpansionFromClangHeader()) {
    // Force the function body to be type-checked and then skip it if there
    // have been any errors. Normally macro expansions are type checked in the module they
    // expand in - this does not apply to swift macros applied to nodes imported from clang,
    // so force type checking of them here if they haven't already, to prevent crashing.
    (void)AFD->getTypecheckedBody();

    // FIXME: Only skip bodies that contain type checking errors.
    // It would be ideal to only skip the function body if it is specifically
    // the source of an error. However, that information isn't available today
    // so instead we avoid emitting all function bodies as soon as any error is
    // encountered.
    if (ctx.hadError())
      return false;
  }

  return true;
}

static bool isEmittedOnDemand(SILModule &M, SILDeclRef constant) {
  if (!constant.hasDecl())
    return false;

  if (constant.isForeign)
    return false;

  auto *d = constant.getDecl();
  auto *dc = d->getDeclContext();

  switch (constant.kind) {
  case SILDeclRef::Kind::Func: {
    auto *fd = cast<FuncDecl>(d);
    if (!isa<ClangModuleUnit>(dc->getModuleScopeContext()) &&
        !fd->hasForcedStaticDispatch()) {
      break;
    }
    // NOTE: This kicks function body type-checking for lazy type-checking so
    // must be checked last.
    return shouldEmitFunctionBody(fd);
  }
  case SILDeclRef::Kind::Allocator: {
    auto *cd = cast<ConstructorDecl>(d);
    // For factories, we don't need to emit a special thunk; the normal
    // foreign-to-native thunk is sufficient.
    if (isa<ClangModuleUnit>(dc->getModuleScopeContext()) &&
        !cd->isFactoryInit() &&
        (dc->getSelfClassDecl() || shouldEmitFunctionBody(cd)))
      return true;

    break;
  }
  case SILDeclRef::Kind::EnumElement:
    return true;
  case SILDeclRef::Kind::DefaultArgGenerator: {
    // Default arguments of C++ functions are only emitted if used.
    if (isa<ClangModuleUnit>(dc->getModuleScopeContext()))
      return true;

    break;
  }
  default:
    break;
  }

  return false;
}

// Legacy emits every body before any pass runs, so the SIL linker never meets
// a function of this unit without its body. On demand, a function that each
// referencing unit emits for itself gets its body from the worklist, which
// can come after a function that references it runs OnDemandSILLinker, which
// asserts on a shared declaration it can't deserialize (D18): a witness thunk
// calls the constructor of an enum case that satisfies a requirement (G-41),
// and a body reads an imported C enum's rawValue through a Clang-synthesized
// getter. Callers: CanonicalSynthesizedFunctionRequest, and
// DiagnosedSILFunctionRequest for each member of a component.
void SILGenModule::emitOnDemandBodiesReferencedBy(SILFunction *f) {
  if (!isEmittingOnDemand())
    return;
  for (auto &block : *f) {
    for (auto &inst : block) {
      auto *ref = dyn_cast<FunctionRefBaseInst>(&inst);
      if (!ref)
        continue;
      auto *callee = ref->getInitiallyReferencedFunction();
      auto calleeRef = callee->getDeclRef();
      if (!calleeRef || !callee->empty() || !forcedFunctions.count(calleeRef) ||
          !isEmittedOnDemand(M, calleeRef))
        continue;
      (void)evaluateOrFatal(getASTContext().evaluator,
                            SILFunctionBodyRequest{calleeRef});
    }
  }
}

/// Whether SILGen emits \p constant as a closure (SILFunction::isClosure).
/// Thunks never are.
static bool isClosure(Lowering::TypeConverter &types, SILDeclRef constant) {
  if (constant.isThunk())
    return false;
  if (constant.getAbstractClosureExpr())
    return true;
  if (!constant.hasDecl())
    return false;
  auto *decl = constant.getDecl();
  switch (constant.kind) {
  case SILDeclRef::Kind::Func:
    // A local function or accessor, or a script's top-level function that
    // captures a local of the top-level code, such as a `guard let` binding.
    // (Script globals aren't lowered captures.)
    return decl->getDeclContext()->isLocalContext() ||
           types.hasLoweredLocalCaptures(constant);
  case SILDeclRef::Kind::PropertyWrapperBackingInitializer:
  case SILDeclRef::Kind::PropertyWrapperInitFromProjectedValue:
  case SILDeclRef::Kind::PropertyWrappedFieldInitAccessor:
    // A local wrapped variable's initializers are closures. A wrapped
    // parameter's aren't: every caller of the function calls them.
    return !isa<ParamDecl>(decl) && decl->getDeclContext()->isLocalContext();
  default:
    return false;
  }
}

SILFunction *SILGenModule::getFunction(SILDeclRef constant,
                                       ForDefinition_t forDefinition) {
  // If we already emitted the function, return it.
  if (auto emitted = getEmittedFunction(constant, forDefinition))
    return emitted;

  auto getBestLocation = [](SILDeclRef ref) -> SILLocation {
    if (ref.hasDecl())
      return ref.getDecl();
    if (ref.loc.isNull())
      return {(Decl *)nullptr};
    if (auto *ace = ref.getAbstractClosureExpr())
      return {ace};
    return {(Decl *)nullptr};
  };

  // Note: Do not provide any SILLocation. You can set it afterwards.
  SILGenFunctionBuilder builder(*this);
  auto &IGM = *this;
  auto *F = builder.getOrCreateFunction(
      getBestLocation(constant), constant, forDefinition,
      [&IGM](SILLocation loc, SILDeclRef constant) -> SILFunction * {
        return IGM.getFunction(constant, NotForDefinition);
      });

  // Note we avoid overwriting the SILDeclRef if already set, this ensures we
  // can catch duplicate symbol clashes.
  if (!F->getDeclRef()) {
    F->setDeclRef(constant);
    F->setIsClosure(isClosure(Types, constant));
  }

  assert(F && "SILFunction should have been defined");

  emittedFunctions[constant] = F;

  auto foundDelayed = delayedFunctions.find(constant);
  if (foundDelayed == delayedFunctions.end()) {
    if (isEmittedOnDemand(M, constant)) {
      if (forcedFunctions.insert(constant).second)
        pendingForcedFunctions.push_back(constant);
      return F;
    }
  }

  // If we delayed emitting this function previously, we need it now.
  if (foundDelayed != delayedFunctions.end()) {
    // Move the function to its proper place within the module.
    M.functions.remove(F);
    SILFunction *insertAfter = getFunctionToInsertAfter(*this,
                                              foundDelayed->second);
    if (!insertAfter) {
      M.functions.push_front(F);
    } else {
      M.functions.insertAfter(insertAfter->getIterator(), F);
    }

    if (forcedFunctions.insert(constant).second)
      pendingForcedFunctions.push_back(constant);
    delayedFunctions.erase(foundDelayed);
  } else {
    // We would have registered a delayed function as "last emitted" when we
    // enqueued. If the function wasn't delayed, then we're emitting it now.
    lastEmittedFunction = constant;
  }

  return F;
}

SILFunction *SILGenModule::getFunctionInterface(SILDeclRef constant) {
  return evaluateOrFatal(getASTContext().evaluator,
                         SILFunctionInterfaceRequest{constant});
}

bool SILGenModule::hasFunction(SILDeclRef constant) {
  return emittedFunctions.count(constant);
}

bool SILGenModule::shouldSkipDecl(Decl *D) {
  if (!D->isAvailableDuringLowering())
    return true;

  if (!getASTContext().SILOpts.SkipNonExportableDecls)
    return false;

  // Declarations nested in functions should be emitted whenever the function
  // containing them should also be emitted.
  if (auto funcContext = D->getDeclContext()->getOutermostFunctionContext())
    return shouldSkipDecl(funcContext->getAsDecl());

  if (D->isExposedToClients())
    return false;

  return true;
}

void SILGenModule::visit(Decl *D) {
  PrettyStackTraceDecl debugStack("silgen visitDecl", D);

  if (shouldSkipDecl(D))
    return;

  ASTVisitor::visit(D);
}

static bool isInPrintFunctionList(AbstractFunctionDecl *fd) {
  if (PrintFunctionAST.empty()) {
    return false;
  }
  auto fnName = SILDeclRef(fd).mangle();
  for (const std::string &printFnName : PrintFunctionAST) {
    if (printFnName == fnName)
      return true;
    if (!printFnName.empty() && printFnName[0] != '$' && !fnName.empty() &&
        fnName[0] == '$' && printFnName == fnName.substr(1)) {
      return true;
    }
  }
  return false;
}

void SILGenModule::visitFuncDecl(FuncDecl *fd) { emitFunction(fd); }

static void diagnoseDuplicateDefinition(SILGenModule &SGM, SILFunction *f,
                                        SILDeclRef constant) {
  auto hasCustomName = [](SILDeclRef constant) {
    if (!constant.isFunc() && constant.kind != SILDeclRef::Kind::Allocator)
      return false;

    auto *D = constant.getDecl();
    return D && D->getAttrs().hasAttribute<SILGenNameAttr>();
  };
  // For functions, users can customize it with silgen_name, otherwise it's
  // likely a compiler bug.
  auto diag = diag::sil_function_redefinition_bug;
  if (hasCustomName(constant) || hasCustomName(f->getDeclRef()))
    diag = diag::sil_function_redefinition;

  SGM.diagnose(constant.getAsRegularLocation(), diag, f->getName());
  if (f->hasLocation())
    SGM.diagnose(f->getLocation(), diag::sil_function_redefinition_note);
}

void SILGenModule::emitFunctionDefinition(SILDeclRef constant, SILFunction *f) {
  if (!f->empty()) {
    diagnoseDuplicateDefinition(*this, f, constant);
    return;
  }

  if (constant.isForeignToNativeThunk()) {
    f->setThunk(IsThunk);
    if (constant.asForeign().isClangGenerated())
      f->setSerializedKind(IsSerialized);

    auto loc = constant.getAsRegularLocation();
    loc.markAutoGenerated();
    auto *dc = loc.getAsDeclContext();
    assert(dc);

    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitForeignToNativeThunk", f);
    SILGenFunction(*this, *f, dc).emitForeignToNativeThunk(constant);
    postEmitFunction(constant, f);
    return;
  }

  if (constant.isNativeToForeignThunk()) {
    auto loc = constant.getAsRegularLocation();
    loc.markAutoGenerated();
    auto *dc = loc.getAsDeclContext();
    assert(dc);

    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitNativeToForeignThunk", f);
    f->setBare(IsBare);
    f->setThunk(IsThunk);
    // If the native function is async, then the foreign entry point is not,
    // so it needs to spawn a detached task in which to run the native
    // implementation, so the actual thunk logic needs to go into a closure
    // implementation function.
    if (constant.hasAsync()) {
      f = SILGenFunction(*this, *f, dc).emitNativeAsyncToForeignThunk(constant);
    }

    SILGenFunction(*this, *f, dc).emitNativeToForeignThunk(constant);

    postEmitFunction(constant, f);
    if (constant.hasAsync())
      canonicalizeSynthesizedOnDemand(f);
    return;
  }

  if (constant.isDistributedThunk()) {
    auto loc = constant.getAsRegularLocation();
    loc.markAutoGenerated();
    auto *dc = loc.getAsDeclContext();
    assert(dc);

    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitDistributedThunk", f);
    f->setBare(IsBare);
    f->setThunk(IsThunk);
    f->setIsDistributed();

    assert(constant.isDistributedThunk());
    SILGenFunction(*this, *f, constant.getFuncDecl())
        .emitFunction(constant.getFuncDecl());

    postEmitFunction(constant, f);
    return;
  }

  if (constant.isBackDeploymentThunk()) {
    auto loc = constant.getAsRegularLocation();
    loc.markAutoGenerated();
    auto *dc = loc.getAsDeclContext();
    assert(dc);

    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitBackDeploymentThunk", f);
    f->setBare(IsBare);
    f->setThunk(IsBackDeployedThunk);

    SILGenFunction(*this, *f, dc).emitBackDeploymentThunk(constant);

    postEmitFunction(constant, f);
    return;
  }

  switch (constant.kind) {
  case SILDeclRef::Kind::Func:
  case SILDeclRef::Kind::DistributedThunk: {
    if (auto *ce = constant.getAbstractClosureExpr()) {
      preEmitFunction(constant, f, ce);
      PrettyStackTraceSILFunction X("silgen closureexpr", f);
      f->createProfiler(constant);
      SILGenFunction(*this, *f, ce).emitClosure(ce);
      postEmitFunction(constant, f);
      break;
    }

    if (constant.isInitAccessor()) {
      auto *accessor = cast<AccessorDecl>(constant.getDecl());
      preEmitFunction(constant, f, accessor);
      PrettyStackTraceSILFunction X("silgen init accessor", f);
      f->createProfiler(constant);
      SILGenFunction(*this, *f, accessor).emitInitAccessor(accessor);
      postEmitFunction(constant, f);
      break;
    }

    auto *fd = cast<FuncDecl>(constant.getDecl());

    preEmitFunction(constant, f, fd);
    PrettyStackTraceSILFunction X("silgen emitFunction", f);
    f->createProfiler(constant);
    SILGenFunction(*this, *f, fd).emitFunction(fd);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::Allocator: {
    auto *decl = cast<ConstructorDecl>(constant.getDecl());

    if (decl->getDeclContext()->getSelfClassDecl() &&
        (decl->isDesignatedInit() ||
         decl->isObjC())) {
      preEmitFunction(constant, f, decl);
      PrettyStackTraceSILFunction X("silgen emitClassConstructorAllocator", f);
      SILGenFunction(*this, *f, decl).emitClassConstructorAllocator(decl);
      postEmitFunction(constant, f);
    } else {
      preEmitFunction(constant, f, decl);
      PrettyStackTraceSILFunction X("silgen emitValueConstructor", f);
      f->createProfiler(constant);
      SILGenFunction(*this, *f, decl).emitValueConstructor(decl);
      postEmitFunction(constant, f);
    }
    break;
  }

  case SILDeclRef::Kind::Initializer: {
    auto *decl = cast<ConstructorDecl>(constant.getDecl());
    assert(decl->getDeclContext()->getSelfClassDecl());

    preEmitFunction(constant, f, decl);
    PrettyStackTraceSILFunction X("silgen constructor initializer", f);
    f->createProfiler(constant);
    SILGenFunction(*this, *f, decl).emitClassConstructorInitializer(decl);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::DefaultArgGenerator: {
    auto *decl = constant.getDecl();
    auto *param = getParameterAt(decl, constant.defaultArgIndex);
    assert(param);

    auto *initDC = param->getDefaultArgumentInitContext();

    switch (param->getDefaultArgumentKind()) {
    case DefaultArgumentKind::Normal: {
      auto arg = param->getTypeCheckedDefaultExpr();
      auto loc = RegularLocation::getAutoGeneratedLocation(arg);
      preEmitFunction(constant, f, loc);
      PrettyStackTraceSILFunction X("silgen default arg initializer", f);
      SILGenFunction SGF(*this, *f, initDC);
      SGF.emitGeneratorFunction(constant, arg);
      postEmitFunction(constant, f);
      break;
    }

    case DefaultArgumentKind::StoredProperty: {
      auto arg = param->getStoredProperty();
      auto loc = RegularLocation::getAutoGeneratedLocation(arg);
      preEmitFunction(constant, f, loc);
      PrettyStackTraceSILFunction X("silgen stored property initializer", f);
      SILGenFunction SGF(*this, *f, initDC);
      SGF.emitGeneratorFunction(constant, arg);
      postEmitFunction(constant, f);
      break;
    }

    default:
      llvm_unreachable("Bad default argument kind");
    }

    break;
  }

  case SILDeclRef::Kind::StoredPropertyInitializer: {
    auto *var = cast<VarDecl>(constant.getDecl());

    auto *pbd = var->getParentPatternBinding();
    unsigned idx = pbd->getPatternEntryIndexForVarDecl(var);
    auto *initDC = pbd->getInitContext(idx);
    auto *init = constant.getInitializationExpr();
    assert(init);

    auto *parentMod = f->getParentModule();
    auto loc = RegularLocation::getAutoGeneratedLocation(init);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitStoredPropertyInitialization", f);
    f->createProfiler(constant);
    SILGenFunction SGF(*this, *f, initDC);
    SGF.emitGeneratorFunction(constant, init, /*EmitProfilerIncrement=*/true);
    postEmitFunction(constant, f);
    // Ensure that the SIL function has a module associated with it. This
    // ensures that SIL serializer serializes the module id for this function
    // correctly. The parent module can be reset when the function's location is
    // updated to the autogenerated location above.
    if (!f->getParentModule())
      f->setParentModule(parentMod);
    break;
  }

  case SILDeclRef::Kind::PropertyWrapperBackingInitializer: {
    auto *var = cast<VarDecl>(constant.getDecl());

    auto loc = RegularLocation::getAutoGeneratedLocation(var);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X(
        "silgen emitPropertyWrapperBackingInitializer", f);

    auto *init = constant.getInitializationExpr();
    assert(init);

    f->createProfiler(constant);
    auto varDC = var->getInnermostDeclContext();
    SILGenFunction SGF(*this, *f, varDC);
    SGF.emitGeneratorFunction(constant, init, /*EmitProfilerIncrement*/ true);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::PropertyWrappedFieldInitAccessor: {
    auto *var = cast<VarDecl>(constant.getDecl());
    auto loc = RegularLocation::getAutoGeneratedLocation(var);

    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen propertyWrappedFieldInitAccessor", f);
    f->createProfiler(constant);

    auto *init = constant.getInitializationExpr();
    assert(init);

    auto varDC = var->getInnermostDeclContext();
    SILGenFunction SGF(*this, *f, varDC);
    SGF.emitPropertyWrappedFieldInitAccessor(constant, init,
                                             /*EmitProfilerIncrement*/ true);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::PropertyWrapperInitFromProjectedValue: {
    auto *var = cast<VarDecl>(constant.getDecl());

    auto loc = RegularLocation::getAutoGeneratedLocation(var);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X(
        "silgen emitPropertyWrapperInitFromProjectedValue", f);

    auto *init = constant.getInitializationExpr();
    assert(init);

    auto varDC = var->getInnermostDeclContext();
    SILGenFunction SGF(*this, *f, varDC);
    SGF.emitGeneratorFunction(constant, init);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::GlobalAccessor: {
    auto *global = cast<VarDecl>(constant.getDecl());
    auto found = delayedGlobals.find(global);
    assert(found != delayedGlobals.end());

    auto *onceToken = found->second.first;
    auto *onceFunc = found->second.second;

    auto loc = RegularLocation::getAutoGeneratedLocation(global);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitGlobalAccessor", f);
    SILGenFunction(*this, *f, global->getDeclContext())
      .emitGlobalAccessor(global, onceToken, onceFunc);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::EnumElement: {
    auto *decl = cast<EnumElementDecl>(constant.getDecl());

    auto loc = RegularLocation::getAutoGeneratedLocation(decl);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen enum constructor", f);
    SILGenFunction(*this, *f, decl->getDeclContext()).emitEnumConstructor(decl);
    postEmitFunction(constant, f);
    break;
  }

  case SILDeclRef::Kind::Destroyer: {
    auto *dd = cast<DestructorDecl>(constant.getDecl());
    preEmitFunction(constant, f, dd);
    PrettyStackTraceSILFunction X("silgen emitDestroyingDestructor", f);
    f->createProfiler(constant);
    SILGenFunction(*this, *f, dd).emitDestroyingDestructor(dd);
    postEmitFunction(constant, f);
    return;
  }

  case SILDeclRef::Kind::IsolatedDeallocator: {
    emitDeallocatorImpl(constant, f);
    return;
  }
  case SILDeclRef::Kind::Deallocator: {
    auto *dd = cast<DestructorDecl>(constant.getDecl());

    if (needsIsolatingDestructor(dd)) {
      auto loc = RegularLocation::getAutoGeneratedLocation(dd);
      preEmitFunction(constant, f, loc);
      PrettyStackTraceSILFunction X("silgen emitIsolatingDestructor", f);
      SILGenFunction(*this, *f, dd).emitIsolatingDestructor(dd);
      postEmitFunction(constant, f);
      return;
    }

    emitDeallocatorImpl(constant, f);
    return;
  }

  case SILDeclRef::Kind::IVarInitializer: {
    auto *cd = cast<ClassDecl>(constant.getDecl());
    auto loc = RegularLocation::getAutoGeneratedLocation(cd);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitDestructor ivar initializer", f);
    SILGenFunction(*this, *f, cd).emitIVarInitializer(constant);
    postEmitFunction(constant, f);
    return;
  }

  case SILDeclRef::Kind::IVarDestroyer: {
    auto *cd = cast<ClassDecl>(constant.getDecl());
    auto loc = RegularLocation::getAutoGeneratedLocation(cd);
    preEmitFunction(constant, f, loc);
    PrettyStackTraceSILFunction X("silgen emitDestructor ivar destroyer", f);
    SILGenFunction(*this, *f, cd).emitIVarDestroyer(constant);
    postEmitFunction(constant, f);
    return;
  }
  case SILDeclRef::Kind::AsyncEntryPoint:
  case SILDeclRef::Kind::EntryPoint: {
    f->setBare(IsBare);
    if (constant.hasFileUnit()) {
      auto *File = constant.getFileUnit();
      // In script mode
      assert(isa<SourceFile>(File) && "Emitting entry-point of non source file?!");
      auto *SF = cast<SourceFile>(File);
      emitEntryPoint(SF, f);
      return;
    }

    auto loc = constant.getAsRegularLocation();
    preEmitFunction(constant, f, loc);
    auto *decl = constant.getDecl();
    auto *dc = decl->getDeclContext();
    PrettyStackTraceSILFunction X("silgen emitArtificialTopLevel", f);
    // In all cases, a constant.kind == EntryPoint indicates the main entrypoint
    // to the program, @main.
    // In the synchronous case, the decl is not async, so emitArtificialTopLevel
    // emits the error unwrapping and call to MainType.$main() into @main.
    //
    // In the async case, emitAsyncMainThreadStart is responsible for generating
    // the contents of @main. This wraps @async_main in a task, passes that task
    // to swift_job_run to execute the first thunk, and starts the runloop to
    // run any additional continuations. The kind is EntryPoint, and the decl is
    // async.
    // When the kind is 'AsyncMain', we are generating @async_main. In this
    // case, emitArtificialTopLevel emits the code for calling MaintType.$main,
    // unwrapping errors, and calling exit(0) into @async_main to run the
    // user-specified main function.
    if (constant.kind == SILDeclRef::Kind::EntryPoint && isa<FuncDecl>(decl) &&
        static_cast<FuncDecl *>(decl)->hasAsync()) {
      SILDeclRef mainEntryPoint = SILDeclRef::getAsyncMainDeclEntryPoint(decl);
      SILGenFunction(*this, *f, dc).emitAsyncMainThreadStart(mainEntryPoint);
    } else {
      SILGenFunction(*this, *f, dc).emitArtificialTopLevel(decl);
    }
    postEmitFunction(constant, f);
    return;
  }
  }
}

/// Whether emitOrDelayFunction may delay \p constant until something
/// references it: an implicit declaration that can't be used externally. The
/// generated C++ header may call implicit ones, such as synthesized accessors
/// and memberwise initializers.
static bool mayDelayEmission(SILModule &M, SILDeclRef constant) {
  auto linkage = constant.getLinkage(ForDefinition);
  return !constant.shouldBeEmittedForDebugger() &&
         !constant.hasUserWrittenCode() &&
         !constant.isDynamicallyReplaceable() &&
         !isPossiblyUsedExternally(linkage, M.isWholeModule()) &&
         !constant.mayBeCalledFromCxxHeader(M);
}

void SILGenModule::emitOrDelayFunction(SILDeclRef constant) {
  assert(!constant.isThunk());
  assert(!constant.isClangImported());

  auto emitAfter = lastEmittedFunction;

  // Implicit decls may be delayed if they can't be used externally.
  bool mayDelay = mayDelayEmission(M, constant);

  if (!mayDelay) {
    // We may visit the same function multiple times in some cases. For
    // instance, the body of a back deployed function is emitted twice (once for
    // the original function and once for the fallback copy emitted into the
    // client), so any nested local functions it contains are visited twice as
    // well. Don't re-emit a definition that we already emitted for this
    // declaration. Note that this checks for a previously emitted function
    // belonging to this specific SILDeclRef rather than just any existing
    // definition of the symbol so that genuine symbol collisions (e.g. via
    // @_silgen_name) are still diagnosed below.
    if (auto *f = getEmittedFunction(constant, ForDefinition)) {
      if (!f->isExternalDeclaration())
        return;
    }

    emitFunctionDefinition(constant, getFunction(constant, ForDefinition));
    return;
  }

  // If the function is already forced then it was previously delayed and then
  // referenced. We don't need to emit or delay it again.
  if (forcedFunctions.contains(constant))
    return;

  if (auto *f = getEmittedFunction(constant, ForDefinition)) {
    emitFunctionDefinition(constant, f);
    return;
  }

  // This is a delayable function so remember how to emit it in case it gets
  // referenced later.
  delayedFunctions.insert({constant, emitAfter});
  // Even though we didn't emit the function now, update the
  // lastEmittedFunction so that we preserve the original ordering that
  // the symbols would have been emitted in.
  lastEmittedFunction = constant;
}

bool SILGenModule::delayFunctionOnDemand(SILDeclRef constant) {
  assert(isEmittingOnDemand());
  assert(!constant.isThunk());
  assert(!constant.isClangImported());

  // As emitOrDelayFunction does, but leave the emission to the caller and
  // the forced function to the coordinator's body scan.
  auto emitAfter = lastEmittedFunction;
  if (!mayDelayEmission(M, constant))
    return false;
  if (forcedFunctions.contains(constant))
    return true;
  if (hasFunction(constant))
    return false;
  delayedFunctions.insert({constant, emitAfter});
  lastEmittedFunction = constant;
  return true;
}

void SILGenModule::preEmitFunction(SILDeclRef constant, SILFunction *F,
                                   SILLocation Loc) {
  assert(F->empty() && "already emitted function?!");

  if (F->getLoweredFunctionType()->isPolymorphic()) {
    auto [genericEnv, capturedEnvs, forwardingSubs]
        = Types.getForwardingSubstitutionsForLowering(constant);
    F->setGenericEnvironment(genericEnv, capturedEnvs, forwardingSubs);
  }

  // Create a debug scope for the function using astNode as source location.
  F->setDebugScope(new (M) SILDebugScope(Loc, F));

  // Initialize F with the constant we created for it.
  F->setDeclRef(constant);
  F->setIsClosure(isClosure(Types, constant));

  // Closures automatically infer [manual_ownership] based on outermost func.
  //
  // We need to add this constraint _prior_ to emitting the closure's body,
  // because the output from SILGen slightly differs because of this constraint
  // when it comes to the CopyExpr and SILMoveOnlyWrappedType usage.
  //
  // If ManualOwnership ends up subsuming those prior mechanisms for an
  // explicit-copy mode, we can move this somewhere else, like postEmitFunction.
  //
  // FIXME: maybe this should happen in SILFunctionBuilder::getOrCreateFunction
  if (getASTContext().LangOpts.hasFeature(Feature::ManualOwnership))
    if (auto *ace = constant.getAbstractClosureExpr())
      if (auto *dc = ace->getOutermostFunctionContext())
        if (auto *decl = dc->getAsDecl())
          if (!decl->isImplicit() &&
              !decl->getAttrs().hasAttribute<NoManualOwnershipAttr>())
            F->setPerfConstraints(PerformanceConstraints::ManualOwnership);

  LLVM_DEBUG(llvm::dbgs() << "lowering ";
             F->printName(llvm::dbgs());
             llvm::dbgs() << " : ";
             F->getLoweredType().print(llvm::dbgs());
             llvm::dbgs() << '\n';
             if (auto *decl = Loc.getAsASTNode<ValueDecl>()) {
               decl->dump(llvm::dbgs());
               llvm::dbgs() << '\n';
             } else if (auto *expr = Loc.getAsASTNode<Expr>()) {
               expr->dump(llvm::dbgs());
               llvm::dbgs() << "\n";
             });
}

void SILGenModule::postEmitFunction(SILDeclRef constant,
                                    SILFunction *F) {
  emitLazyConformancesForFunction(F);

  auto sig = Types.getGenericSignatureWithCapturedEnvironments(constant);
  recontextualizeCapturedLocalArchetypes(F, sig);

  assert(!F->isExternalDeclaration() && "did not emit any function body?!");
  LLVM_DEBUG(llvm::dbgs() << "lowered sil:\n";
             F->print(llvm::dbgs()));
  F->verifyIncompleteOSSA();

  emitDifferentiabilityWitnessesForFunction(constant, F);
}

void SILGenModule::emitDifferentiabilityWitnessesForFunction(
    SILDeclRef constant, SILFunction *F) {
  // Visit `@differentiable` attributes and generate SIL differentiability
  // witnesses.
  // Skip if the SILDeclRef is a:
  // - Default argument generator function.
  // - Thunk.
  if (!constant.hasDecl() || !constant.getAbstractFunctionDecl())
    return;
  if (constant.kind == SILDeclRef::Kind::DefaultArgGenerator ||
      constant.isThunk())
    return;
  auto *AFD = constant.getAbstractFunctionDecl();
  auto emitWitnesses = [&](DeclAttributes &Attrs) {
    for (auto *diffAttr : Attrs.getAttributes<DifferentiableAttr>()) {
      assert((!F->getLoweredFunctionType()->getSubstGenericSignature() ||
              diffAttr->getDerivativeGenericSignature()) &&
             "Type-checking should resolve derivative generic signatures for "
             "all original SIL functions with generic signatures");
      auto *resultIndices =
        autodiff::getFunctionSemanticResultIndices(AFD,
                                                   diffAttr->getParameterIndices());
      auto witnessGenSig =
          autodiff::getDifferentiabilityWitnessGenericSignature(
              AFD->getGenericSignature(),
              diffAttr->getDerivativeGenericSignature());
      AutoDiffConfig config(diffAttr->getParameterIndices(), resultIndices,
                            witnessGenSig);
      emitDifferentiabilityWitness(AFD, F, DifferentiabilityKind::Reverse,
                                   config, /*jvp*/ nullptr,
                                   /*vjp*/ nullptr, diffAttr);
    }
  };
  if (auto *accessor = dyn_cast<AccessorDecl>(AFD))
    if (accessor->isGetter())
      emitWitnesses(accessor->getStorage()->getAttrs());
  emitWitnesses(AFD->getAttrs());
}

SILDifferentiabilityWitness *SILGenModule::emitDifferentiabilityWitness(
    AbstractFunctionDecl *originalAFD, SILFunction *originalFunction,
    DifferentiabilityKind diffKind, const AutoDiffConfig &config,
    SILFunction *jvp, SILFunction *vjp, const DeclAttribute *attr) {
  assert(isa<DifferentiableAttr>(attr) || isa<DerivativeAttr>(attr));
  auto *origFnType = originalAFD->getInterfaceType()->castTo<AnyFunctionType>();
  auto origSilFnType = originalFunction->getLoweredFunctionType();
  auto *silParamIndices =
      autodiff::getLoweredParameterIndices(config.parameterIndices, origFnType);
  bool isDefaultDerivative =
      isa<ProtocolDecl>(originalAFD->getDeclContext()) &&
      !originalAFD->getAttrs().hasAttribute<DifferentiableAttr>();

  // NOTE(TF-893): Extending capacity is necessary when `origSilFnType` has
  // parameters corresponding to captured variables. These parameters do not
  // appear in the type of `origFnType`.
  // TODO: If possible, change `autodiff::getLoweredParameterIndices` to
  // take `CaptureInfo` into account.
  if (origSilFnType->getNumParameters() > silParamIndices->getCapacity())
    silParamIndices = silParamIndices->extendingCapacity(
        getASTContext(), origSilFnType->getNumParameters());

  // Get or create new SIL differentiability witness.
  // Witness already exists when there are two `@derivative` attributes
  // (registering JVP and VJP functions) for the same derivative function
  // configuration.
  // Witness JVP and VJP are set below.
  AutoDiffConfig silConfig(silParamIndices, config.resultIndices,
                           config.derivativeGenericSignature);
  SILDifferentiabilityWitnessKey key = {
      originalFunction->getName(), diffKind, silConfig};
  auto *diffWitness = M.lookUpDifferentiabilityWitness(key);
  if (!diffWitness) {
    // Differentiability witnesses have the same linkage as the original
    // function, stripping external. For @_alwaysEmitIntoClient original
    // functions, force PublicNonABI linkage of the differentiability witness so
    // we can serialize it (the original function itself might be HiddenExternal
    // in this case if we only have declaration without definition).
    auto linkage =
        originalFunction->isAlwaysEmitIntoClient()
            ? SILLinkage::PublicNonABI
            : stripExternalFromLinkage(originalFunction->getLinkage());
    diffWitness = SILDifferentiabilityWitness::createDefinition(
        M, linkage, originalFunction, diffKind, silConfig.parameterIndices,
        silConfig.resultIndices, config.derivativeGenericSignature,
        /*jvp*/ nullptr, /*vjp*/ nullptr,
        /*isSerialized*/ hasPublicVisibility(linkage), isDefaultDerivative,
        attr);
  }

  // Set derivative function in differentiability witness.
  auto setDerivativeInDifferentiabilityWitness =
      [&](AutoDiffDerivativeFunctionKind kind, SILFunction *derivative) {
        auto derivativeThunk = getOrCreateCustomDerivativeThunk(
            originalAFD, originalFunction, derivative, silConfig, kind);
        // Check for existing same derivative.
        // TODO(TF-835): Remove condition below and simplify assertion to
        // `!diffWitness->getDerivative(kind)` after `@derivative` attribute
        // type-checking no longer generates implicit `@differentiable`
        // attributes.
        auto *existingDerivative = diffWitness->getDerivative(kind);
        if (existingDerivative && existingDerivative == derivativeThunk)
          return;
        assert(!existingDerivative &&
               "SIL differentiability witness already has a different existing "
               "derivative");
        diffWitness->setDerivative(kind, derivativeThunk);
      };
  if (jvp)
    setDerivativeInDifferentiabilityWitness(AutoDiffDerivativeFunctionKind::JVP,
                                            jvp);
  if (vjp)
    setDerivativeInDifferentiabilityWitness(AutoDiffDerivativeFunctionKind::VJP,
                                            vjp);
  return diffWitness;
}

void SILGenModule::emitAbstractFuncDecl(AbstractFunctionDecl *AFD) {
  if (isInPrintFunctionList(AFD)) {
    auto &out = llvm::errs();
    AFD->dump(out);
  }
  
  // Emit default arguments and property wrapper initializers.
  emitArgumentGenerators(AFD, AFD->getParameters());

  ASSERT(ABIRoleInfo(AFD).providesAPI()
            && "emitAbstractFuncDecl() on ABI-only decl?");

  // Exported to C with the thunk model (@_cdecl, or @objc on a top-level
  // function with bridged types): emit the native-to-foreign thunk carrying
  // the C symbol name. C-compatible @objc globals use the @c single-symbol
  // model and need no thunk.
  if (AFD->getCDeclKind() == ForeignLanguage::ObjectiveC &&
      !AFD->hasOnlyCEntryPoint()) {
    auto thunk = SILDeclRef(AFD).asForeign();
    if (!hasFunction(thunk))
      emitNativeToForeignThunk(thunk);
  }

  emitDistributedThunkForDecl(AFD);

  // If \p AFD has an `any P` / `some P` `@Resolvable protocol` parameter
  // or result, also emit the recipient-side thunk that adapts between the
  // wire-level proxy stub `$P` and the user-facing `any P` / `some P`
  // for the call into \p AFD itself.
  emitDistributedResolvableProxyAdapterThunkForDecl(AFD);

  // A member of a back-deployed type that has no body, such as the implicit
  // members of a derived conformance when the module is built from its
  // textual interface, has nothing to use as a fallback.
  if (AFD->isBackDeployed() && !isa<DestructorDecl>(AFD) &&
      (AFD->hasBody() || AFD->getAttrs().hasAttribute<BackDeployedAttr>() ||
       (isa<AccessorDecl>(AFD) &&
        cast<AccessorDecl>(AFD)->getStorage()
            ->getAttrs().hasAttribute<BackDeployedAttr>()))) {
    // Emit the fallback function that will be used when the original function
    // is unavailable at runtime.
    auto fallback = SILDeclRef(AFD).asBackDeploymentKind(
        SILDeclRef::BackDeploymentKind::Fallback);
    emitFunctionDefinition(fallback, getFunction(fallback, ForDefinition));

    // Emit the thunk that either invokes the original function or the fallback
    // function depending on the availability of the original.
    auto thunk = SILDeclRef(AFD).asBackDeploymentKind(
        SILDeclRef::BackDeploymentKind::Thunk);
    emitBackDeploymentThunk(thunk);
  }

  // Emit differentiability witness for the function referenced in
  // @derivative(of:) attribute registering current function as VJP / JVP.
  // Differentiability witnesses for a function could originate either from its
  // @differentiable attribute or from explicit @derivative(of:) attribute on
  // the derivative. In the latter case the derivative itself might not be
  // emitted, while original function is (e.g. original function is @inlineable,
  // but derivative is @usableFromInline). Ensure the differentiability witness
  // originating from @derivative(of:) is emitted even if we're not going to
  // emit body of the derivative.
  for (auto *derivAttr : AFD->getAttrs().getAttributes<DerivativeAttr>()) {
    (void)emitWitnessForDerivativeAttr(AFD, derivAttr);
  }
}

SILDifferentiabilityWitness *
SILGenModule::emitWitnessForDerivativeAttr(AbstractFunctionDecl *afd,
                                            DerivativeAttr *derivAttr) {
  auto *f = getFunction(SILDeclRef(afd), NotForDefinition);
  SILFunction *jvp = nullptr, *vjp = nullptr;
  switch (derivAttr->getDerivativeKind()) {
  case AutoDiffDerivativeFunctionKind::JVP:
    jvp = f;
    break;
  case AutoDiffDerivativeFunctionKind::VJP:
    vjp = f;
    break;
  }
  SILDifferentiabilityWitness *lastWitness = nullptr;
  for (auto *origAFD : derivAttr->getOriginalFunctions(getASTContext())) {
    auto origDeclRef =
        SILDeclRef(origAFD).asForeign(requiresForeignEntryPoint(origAFD));
    auto *origFn = getFunction(origDeclRef, NotForDefinition);
    auto witnessGenSig = autodiff::getDifferentiabilityWitnessGenericSignature(
        origAFD->getGenericSignature(), afd->getGenericSignature());
    auto *resultIndices = autodiff::getFunctionSemanticResultIndices(
        origAFD, derivAttr->getParameterIndices());
    AutoDiffConfig config(derivAttr->getParameterIndices(), resultIndices,
                          witnessGenSig);
    lastWitness = emitDifferentiabilityWitness(origAFD, origFn,
                                              DifferentiabilityKind::Reverse,
                                              config, jvp, vjp, derivAttr);
  }
  return lastWitness;
}

void SILGenModule::emitFunction(FuncDecl *fd) {
  assert(!shouldSkipDecl(fd));

  // A body-less '@specialized': prepare the specialized bodies it asks for.
  if (SpecializedAttr::isSpecializationDeclaration(fd)) {
    prepareSpecializationDeclaration(fd);
    return;
  }

  SILDeclRef::Loc decl = fd;

  emitAbstractFuncDecl(fd);

  if (shouldEmitFunctionBody(fd)) {
    Types.setCaptureTypeExpansionContext(SILDeclRef(fd), M);
    emitOrDelayFunction(SILDeclRef(decl, fd->hasOnlyCEntryPoint()));
  }
}

void SILGenModule::prepareSpecializationDeclaration(AbstractFunctionDecl *fd) {
  for (auto *attr : fd->getAttrs().getAttributes<SpecializedAttr>()) {
    // 1. The imported function it names, skipping non-exported attributes.
    auto *target = dyn_cast_or_null<AbstractFunctionDecl>(
        attr->getTargetFunctionDecl(fd));
    if (!attr->isExported() || !target)
      continue;
    auto sig = attr->getSpecializedSignature(fd);
    // 2. Its entry points.
    SmallVector<SILDeclRef, 2> constants;
    if (isa<ConstructorDecl>(target)) {
      // Every initializer.
      constants.push_back(SILDeclRef(target, SILDeclRef::Kind::Allocator));
      // + designated class init.
      if (target->getDeclContext()->getSelfClassDecl() &&
          cast<ConstructorDecl>(target)->isDesignatedInit())
        constants.push_back(SILDeclRef(target, SILDeclRef::Kind::Initializer));
    } else {
      // Functions.
      constants.push_back(SILDeclRef(target));
    }
    // 3. Prepare each, or report once why its body can't be created.
    for (auto constant : constants)
      if (!prepareExportedSpecialization(constant, sig)) {
        diagnose(fd->getLoc(), diag::specialized_declaration_body_unavailable,
                 target->getName(),
                 getFunction(constant, NotForDefinition)->isDefinition());
        break;
      }
  }
}

bool SILGenModule::prepareExportedSpecialization(
    SILDeclRef constant, GenericSignature specializedSig) {
  // 1. Load the imported function's serialized body.
  auto *f = getFunction(constant, NotForDefinition);
  if (f->isExternalDeclaration())
    M.loadFunction(f, SILModule::LinkingMode::LinkAll);
  // 2. Give up if there's none, or it may not be specialized.
  if (!f->hasBodyForImportedSpecialization())
    return false;
  // 3. Make sure the function carries the request as a SIL attribute.
  if (llvm::none_of(f->getSpecializeAttrs(), [&](SILSpecializeAttr *attr) {
        return attr->isExported() &&
               attr->getSpecializedSignature().getCanonicalSignature() ==
                   specializedSig.getCanonicalSignature();
      }))
    f->addSpecializeAttr(SILSpecializeAttr::create(
        M, specializedSig, /*typeErasedParams=*/{}, /*exported=*/true,
        SILSpecializeAttr::SpecializationKind::Full, /*target=*/nullptr,
        Identifier(), M.getSwiftModule(), AvailabilityRange::alwaysAvailable(),
        /*isSpecializedSpelling=*/true));
  // 4. Record that this module creates it (weak, see LinkEntity).
  M.addExportedSpecializationOfImportedFunction(constant, specializedSig,
                                                /*createdHere=*/true);
  return true;
}

void SILGenModule::addGlobalVariable(VarDecl *global) {
  // We create SILGlobalVariable here.
  getSILGlobalVariable(global, ForDefinition);
}

void SILGenModule::emitConstructor(ConstructorDecl *decl) {
  // A body-less '@specialized': prepare the specialized bodies it asks for.
  if (SpecializedAttr::isSpecializationDeclaration(decl)) {
    prepareSpecializationDeclaration(decl);
    return;
  }

  // FIXME: Handle 'self' like any other argument here.
  // Emit any default argument getter functions.
  emitAbstractFuncDecl(decl);

  // We never emit constructors in protocols.
  if (isa<ProtocolDecl>(decl->getDeclContext()))
    return;

  SILDeclRef constant(decl);
  DeclContext *declCtx = decl->getDeclContext();

  if (declCtx->getSelfClassDecl()) {
    // Designated initializers for classes, as well as @objc convenience
    // initializers, have separate entry points for allocation and
    // initialization.
    if (decl->isDesignatedInit() || decl->isObjC()) {
      emitOrDelayFunction(constant);

      if (shouldEmitFunctionBody(decl)) {
        SILDeclRef initConstant(decl, SILDeclRef::Kind::Initializer);
        emitOrDelayFunction(initConstant);
      }

      return;
    }
  }

  // Struct and enum constructors do everything in a single function, as do
  // non-@objc convenience initializers for classes.
  if (shouldEmitFunctionBody(decl)) {
    emitOrDelayFunction(constant);
  }
}

bool SILGenModule::emitClosure(AbstractClosureExpr *e,
                               const FunctionTypeInfo &closureInfo) {
  Types.setCaptureTypeExpansionContext(SILDeclRef(e), M);

  SILFunction *f = nullptr;
  Types.withClosureTypeInfo(e, closureInfo, [&] {
    SILDeclRef constant(e);
    f = getFunction(constant, ForDefinition);

    // Generate the closure function, if we haven't already.
    //
    // We may visit the same closure expr multiple times in some cases,
    // for instance, when closures appear as in-line initializers of stored
    // properties. In these cases the closure will be emitted into every
    // initializer of the containing type.
    if (!f->isExternalDeclaration()) {
      // If the SILDeclRef mismatches, we have a definition conflict.
      if (f->getDeclRef() != constant) {
        diagnoseDuplicateDefinition(*this, f, constant);
        f = nullptr;
      }
      return;
    }

    // Emit property wrapper argument generators.
    emitArgumentGenerators(e, e->getParameters());

    emitFunctionDefinition(constant, f);
  });

  return !f;
}

/// Determine whether the given class requires a separate instance
/// variable initialization method.
static bool requiresIVarInitialization(SILGenModule &SGM, ClassDecl *cd) {
  if (!cd->requiresStoredPropertyInits())
    return false;

  for (Decl *member : cd->getImplementationContext()->getAllMembers()) {
    auto pbd = dyn_cast<PatternBindingDecl>(member);
    if (!pbd) continue;

    for (auto i : range(pbd->getNumPatternEntries()))
      if (pbd->getExecutableInit(i))
        return true;
  }

  return false;
}

bool SILGenModule::hasNonTrivialIVars(ClassDecl *cd) {
  for (Decl *member : cd->getImplementationContext()->getAllMembers()) {
    auto *vd = dyn_cast<VarDecl>(member);
    if (!vd || !vd->hasStorage()) continue;

    auto props = Types.getTypeProperties(
        vd->getTypeInContext(),
        TypeExpansionContext::maximalResilienceExpansionOnly());
    if (!props.isTrivial())
      return true;
  }

  return false;
}

bool SILGenModule::requiresIVarDestroyer(ClassDecl *cd) {
  // Only needed if we have non-trivial ivars, we're not a root class, and
  // the superclass is not @objc.
  return (hasNonTrivialIVars(cd) &&
          cd->getSuperclassDecl() &&
          !cd->getSuperclassDecl()->hasClangNode());
}

/// TODO: This needs a better name.
void SILGenModule::emitObjCAllocatorDestructor(ClassDecl *cd,
                                               DestructorDecl *dd) {

  const bool isActorIsolated = needsIsolatingDestructor(dd);

  // Emit the isolated deallocating destructor.
  // If emitted, it implements actual deallocating and deallocating destructor
  // only switches executor
  if (dd->hasBody() && !dd->isBodySkipped() && isActorIsolated) {
    SILDeclRef dealloc(dd, SILDeclRef::Kind::IsolatedDeallocator);
    emitFunctionDefinition(dealloc, getFunction(dealloc, ForDefinition));
  }

  // Emit the native deallocating destructor for -dealloc.
  // Destructors are a necessary part of class metadata, so can't be delayed.
  if (shouldEmitFunctionBody(dd)) {
    SILDeclRef dealloc(dd, SILDeclRef::Kind::Deallocator);
    emitFunctionDefinition(dealloc, getFunction(dealloc, ForDefinition));

    // Emit the Objective-C -dealloc entry point if it has
    // something to do beyond messaging the superclass's -dealloc.
    if (!dd->getBody()->empty() || isActorIsolated)
      emitObjCDestructorThunk(dd);
  }

  // Emit the ivar initializer, if needed.
  if (requiresIVarInitialization(*this, cd)) {
    auto ivarInitializer = SILDeclRef(cd, SILDeclRef::Kind::IVarInitializer)
      .asForeign();
    emitFunctionDefinition(ivarInitializer,
                           getFunction(ivarInitializer, ForDefinition));
  }

  // Emit the ivar destroyer, if needed.
  if (hasNonTrivialIVars(cd)) {
    auto ivarDestroyer = SILDeclRef(cd, SILDeclRef::Kind::IVarDestroyer)
      .asForeign();
    emitFunctionDefinition(ivarDestroyer,
                           getFunction(ivarDestroyer, ForDefinition));
  }
}

void SILGenModule::emitDeallocatorImpl(SILDeclRef constant, SILFunction *f) {
  auto *dd = cast<DestructorDecl>(constant.getDecl());
  auto *nom = dd->getDeclContext()->getSelfNominalTypeDecl();

  if (auto *cd = dyn_cast<ClassDecl>(nom)) {
    if (usesObjCAllocator(cd)) {
      preEmitFunction(constant, f, dd);
      PrettyStackTraceSILFunction X("silgen emitDestructor -dealloc", f);
      f->createProfiler(constant);
      SILGenFunction(*this, *f, dd).emitObjCDestructor(constant);
      postEmitFunction(constant, f);
      return;
    }
  }

  auto loc = RegularLocation::getAutoGeneratedLocation(dd);
  preEmitFunction(constant, f, loc);
  PrettyStackTraceSILFunction X("silgen emitDeallocatingDestructor", f);
  bool isIsolated = constant.kind == SILDeclRef::Kind::IsolatedDeallocator;
  SILGenFunction(*this, *f, dd).emitDeallocatingDestructor(dd, isIsolated);

  postEmitFunction(constant, f);
  return;
}

void SILGenModule::emitDestructor(ClassDecl *cd, DestructorDecl *dd) {
  emitAbstractFuncDecl(dd);
  
  // Emit the ivar destroyer, if needed.
  if (requiresIVarDestroyer(cd)) {
    SILDeclRef ivarDestroyer(cd, SILDeclRef::Kind::IVarDestroyer);
    emitFunctionDefinition(ivarDestroyer,
                           getFunction(ivarDestroyer, ForDefinition));
  }

  // If the class would use the Objective-C allocator, only emit -dealloc.
  if (usesObjCAllocator(cd)) {
    emitObjCAllocatorDestructor(cd, dd);
    return;
  }

  // Emit the destroying destructor.
  // Destructors are a necessary part of class metadata, so can't be delayed.
  if (shouldEmitFunctionBody(dd)) {
    SILDeclRef destroyer(dd, SILDeclRef::Kind::Destroyer);
    emitFunctionDefinition(destroyer, getFunction(destroyer, ForDefinition));
  }

  // Emit the isolated deallocating destructor.
  // If emitted, it implements actual deallocating and deallocating destructor
  // only switches executor
  if (needsIsolatingDestructor(dd)) {
    SILDeclRef deallocator(dd, SILDeclRef::Kind::IsolatedDeallocator);
    emitFunctionDefinition(deallocator,
                           getFunction(deallocator, ForDefinition));
  }

  // Emit the deallocating destructor.
  {
    SILDeclRef deallocator(dd, SILDeclRef::Kind::Deallocator);
    emitFunctionDefinition(deallocator,
                           getFunction(deallocator, ForDefinition));
  }
}

void SILGenModule::emitMoveOnlyDestructor(NominalTypeDecl *cd,
                                          DestructorDecl *dd) {
  assert(!cd->canBeCopyable());

  emitAbstractFuncDecl(dd);

  // Emit the deallocating destructor if we have a body.
  if (shouldEmitFunctionBody(dd)) {
    SILDeclRef deallocator(dd, SILDeclRef::Kind::Deallocator);
    emitFunctionDefinition(deallocator,
                           getFunction(deallocator, ForDefinition));

    // Clients of a back-deployed type emit their own copy of its deinit when
    // needed.
    if (dd->isBackDeployed()) {
      auto fallback = deallocator.asBackDeploymentKind(
          SILDeclRef::BackDeploymentKind::Fallback);
      emitFunctionDefinition(fallback, getFunction(fallback, ForDefinition));
    }
  }
}

void SILGenModule::emitDefaultArgGenerator(SILDeclRef constant,
                                           ParamDecl *param) {
  if (param->hasDefaultArgumentGenerator())
    emitOrDelayFunction(constant);
}

void SILGenModule::
emitStoredPropertyInitialization(PatternBindingDecl *pbd, unsigned i) {
  // The SIL emitted for property init expressions is only needed by clients of
  // resilient modules if the property belongs to a frozen type. When
  // -experimental-skip-non-exportable-decls is specified, skip emitting
  // property inits if possible.
  if (M.getOptions().SkipNonExportableDecls &&
      !pbd->getAnchoringVarDecl(i)->isInitExposedToClients())
    return;

  // Force the executable init to be type checked before emission.
  if (!pbd->getCheckedAndContextualizedExecutableInit(i))
    return;

  auto *var = pbd->getAnchoringVarDecl(i);
  SILDeclRef constant(var, SILDeclRef::Kind::StoredPropertyInitializer);
  emitOrDelayFunction(constant);
}

void SILGenModule::
emitPropertyWrapperBackingInitializer(VarDecl *var) {
  if (M.getOptions().SkipNonExportableDecls)
    return;

  auto initInfo = var->getPropertyWrapperInitializerInfo();

  if (initInfo.hasInitFromWrappedValue()) {
    // FIXME: Fully typecheck the original property's init expression on-demand
    // for lazy typechecking mode.

    SILDeclRef constant(var, SILDeclRef::Kind::PropertyWrapperBackingInitializer);
    emitOrDelayFunction(constant);
  }

  if (initInfo.hasInitFromProjectedValue()) {
    SILDeclRef constant(var, SILDeclRef::Kind::PropertyWrapperInitFromProjectedValue);
    emitOrDelayFunction(constant);
  }
}

void SILGenModule::emitPropertyWrappedFieldInitAccessor(VarDecl *var) {
  SILDeclRef constant(var, SILDeclRef::Kind::PropertyWrappedFieldInitAccessor);
  emitOrDelayFunction(constant);
}

SILFunction *SILGenModule::emitLazyGlobalInitializer(StringRef funcName,
                                                 PatternBindingDecl *binding,
                                                     unsigned pbdEntry) {
  ASTContext &C = M.getASTContext();
  auto *onceBuiltin =
      cast<FuncDecl>(getBuiltinValueDecl(C, C.getIdentifier("once")));
  auto blockParam = onceBuiltin->getParameters()->get(1);
  auto *initType = blockParam->getTypeInContext()->castTo<FunctionType>();
  auto initSILType = cast<SILFunctionType>(
      Types.getLoweredRValueType(TypeExpansionContext::minimal(), initType));

  SILGenFunctionBuilder builder(*this);
  auto *f = builder.createFunction(
      SILLinkage::Private, funcName, initSILType,
      ActorIsolation::forUnspecified(), nullptr, SILLocation(binding),
      IsNotBare, IsNotTransparent, IsNotSerialized, IsNotDynamic,
      IsNotDistributed, IsNotRuntimeAccessible);
  f->setSpecialPurpose(SILFunction::Purpose::GlobalInitOnceFunction);
  f->setDebugScope(new (M) SILDebugScope(RegularLocation(binding), f));
  auto dc = binding->getDeclContext();
  SILGenFunction(*this, *f, dc).emitLazyGlobalInitializer(binding, pbdEntry);
  emitLazyConformancesForFunction(f);
  f->verifyIncompleteOSSA();
  canonicalizeSynthesizedOnDemand(f);

  return f;
}

void SILGenModule::emitGlobalAccessor(VarDecl *global,
                                      SILGlobalVariable *onceToken,
                                      SILFunction *onceFunc) {
  SILDeclRef accessor(global, SILDeclRef::Kind::GlobalAccessor);
  delayedGlobals[global] = std::make_pair(onceToken, onceFunc);
  if (!isEmittingOnDemand()) {
    emitOrDelayFunction(accessor);
    return;
  }
  // On demand, as emitOrDelayFunction: delay it, or emit its body now, in
  // legacy's order. The coordinator's sweep canonicalizes it.
  if (delayFunctionOnDemand(accessor))
    return;
  (void)evaluateOrFatal(getASTContext().evaluator,
                        SILFunctionBodyRequest{accessor});
}

void SILGenModule::emitArgumentGenerators(SILDeclRef::Loc decl,
                                          ParameterList *paramList) {
  unsigned index = 0;
  for (auto param : *paramList) {
    if (param->isDefaultArgument())
      emitDefaultArgGenerator(SILDeclRef::getDefaultArgGenerator(decl, index),
                              param);

    if (param->hasExternalPropertyWrapper())
      emitPropertyWrapperBackingInitializer(param);

    ++index;
  }
}

void SILGenModule::emitObjCMethodThunk(FuncDecl *method) {
  auto thunk = SILDeclRef(method).asForeign();

  // Don't emit the thunk if it already exists.
  if (hasFunction(thunk))
    return;

  // ObjC entry points are always externally usable, so can't be delay-emitted.
  emitNativeToForeignThunk(thunk);
}

void SILGenModule::emitObjCPropertyMethodThunks(AbstractStorageDecl *prop) {
  auto *getter = prop->getOpaqueAccessor(AccessorKind::Get);

  // If we don't actually need an entry point for the getter, do nothing.
  if (!getter || !requiresObjCMethodEntryPoint(getter))
    return;

  auto getterRef = SILDeclRef(getter, SILDeclRef::Kind::Func).asForeign();

  // Don't emit the thunks if they already exist.
  if (hasFunction(getterRef))
    return;

  // ObjC entry points are always externally usable, so emitting can't be
  // delayed.
  emitNativeToForeignThunk(getterRef);

  if (!prop->isSettable(prop->getDeclContext()))
    return;

  // FIXME: Add proper location.
  auto *setter = prop->getOpaqueAccessor(AccessorKind::Set);

  // Don't emit a thunk for a setter that won't be emitted itself.
  if (shouldSkipDecl(setter))
    return;

  auto setterRef = SILDeclRef(setter, SILDeclRef::Kind::Func).asForeign();
  emitNativeToForeignThunk(setterRef);
}

void SILGenModule::emitObjCConstructorThunk(ConstructorDecl *constructor) {
  auto thunk = SILDeclRef(constructor, SILDeclRef::Kind::Initializer)
    .asForeign();

  // Don't emit the thunk if it already exists.
  if (hasFunction(thunk))
    return;
  // ObjC entry points are always externally usable, so emitting can't be
  // delayed.
  emitNativeToForeignThunk(thunk);
}

void SILGenModule::emitObjCDestructorThunk(DestructorDecl *destructor) {
  auto thunk = SILDeclRef(destructor, SILDeclRef::Kind::Deallocator)
    .asForeign();

  // Don't emit the thunk if it already exists.
  if (hasFunction(thunk))
    return;

  emitNativeToForeignThunk(thunk);
}

void SILGenModule::visitPatternBindingDecl(PatternBindingDecl *pd) {
  for (auto i : range(pd->getNumPatternEntries()))
    if (pd->getExecutableInit(i))
      emitGlobalInitialization(pd, i);
}

void SILGenModule::visitVarDecl(VarDecl *vd) {
  if (vd->hasStorage())
    addGlobalVariable(vd);

  visitEmittedAccessors(vd, [&](AccessorDecl *accessor) {
    emitFunction(accessor);
  });

  tryEmitPropertyDescriptor(vd);
}

void SILGenModule::visitSubscriptDecl(SubscriptDecl *sd) {
  llvm_unreachable("top-level subscript?");
}

void SILGenModule::visitMissingDecl(MissingDecl *sd) {
  llvm_unreachable("missing decl in SILGen");
}

void SILGenModule::visitMacroDecl(MacroDecl *d) {
  // nothing to emit for macros
}

void SILGenModule::visitMacroExpansionDecl(MacroExpansionDecl *d) {
  // Expansion already visited as auxiliary decls.
}

void SILGenModule::visitEmittedAccessors(
    AbstractStorageDecl *D, llvm::function_ref<void(AccessorDecl *)> callback) {
  D->visitEmittedAccessors([&](AccessorDecl *accessor) {
    if (shouldSkipDecl(accessor))
      return;

    callback(accessor);
  });
}

bool
SILGenModule::canStorageUseStoredKeyPathComponent(AbstractStorageDecl *decl,
                                                  ResilienceExpansion expansion) {
  // If the declaration is resilient, we have to treat the component as
  // computed.
  if (decl->isResilient(M.getSwiftModule(), expansion))
    return false;

  auto strategy = decl->getAccessStrategy(
      AccessSemantics::Ordinary,
      decl->supportsMutation() ? AccessKind::ReadWrite : AccessKind::Read,
      M.getSwiftModule(), expansion, std::nullopt,
      /*useOldABI=*/false);
  switch (strategy.getKind()) {
  case AccessStrategy::Storage: {
    // Keypaths rely on accessors to handle the special behavior of weak,
    // unowned, or static properties.
    if (decl->getInterfaceType()->is<ReferenceStorageType>() ||
        decl->isStatic())
      return false;

    // Use accessors, which sign and authenticate, for __ptrauth fields.
    if (auto *var = dyn_cast<VarDecl>(decl)) {
      if (M.getOptions().EnableImportPtrauthFieldFunctionPointers &&
          var->getPointerAuthQualifier().isPresent())
        return false;
    }

    // If the field offset depends on the generic instantiation, we have to
    // load it from metadata when instantiating the keypath component.
    //
    // However the metadata offset itself will not be fixed if the superclass
    // is resilient. Fall back to treating the property as computed in this
    // case.
    //
    // See the call to getClassFieldOffsetOffset() inside
    // emitKeyPathComponent().
    if (auto *parentClass = dyn_cast<ClassDecl>(decl->getDeclContext())) {
      if (parentClass->isGenericContext()) {
        auto ancestry = parentClass->checkAncestry();
        if (ancestry.contains(AncestryFlags::ResilientOther))
          return false;
      }
    }

    // If the stored value would need to be reabstracted in fully opaque
    // context, then we have to treat the component as computed.
    auto componentObjTy = decl->getValueInterfaceType();
    if (auto genericEnv =
              decl->getInnermostDeclContext()->getGenericEnvironmentOfContext())
      componentObjTy = genericEnv->mapTypeIntoEnvironment(componentObjTy);
    auto storageTy = M.Types.getSubstitutedStorageType(
        TypeExpansionContext::minimal(), decl, componentObjTy);
    auto opaqueTy = M.Types.getLoweredRValueType(
        TypeExpansionContext::noOpaqueTypeArchetypesSubstitution(expansion),
        AbstractionPattern::getOpaque(), componentObjTy);

    return storageTy.getASTType() == opaqueTy;
  }
  case AccessStrategy::DirectToAccessor:
  case AccessStrategy::DispatchToAccessor:
  case AccessStrategy::MaterializeToTemporary:
  case AccessStrategy::DispatchToDistributedThunk:
    return false;
  }
  llvm_unreachable("unhandled strategy");
}

static bool canStorageUseTrivialDescriptor(SILGenModule &SGM,
                                           AbstractStorageDecl *decl) {
  // A property can use a trivial property descriptor if the key path component
  // that an external module would form given publicly-exported information
  // about the property is never equivalent to the canonical component for the
  // key path.
  // This means that the property isn't stored (without promising to be always
  // stored) and doesn't have a setter with less-than-public visibility.
  auto expansion = ResilienceExpansion::Maximal;

  if (!SGM.M.getSwiftModule()->isResilient()) {
    if (SGM.canStorageUseStoredKeyPathComponent(decl, expansion)) {
      // External modules can't directly access storage, unless this is a
      // property in a fixed-layout type.
      // Assert here as key path component cannot refer to a static var.
      assert(!decl->isStatic());
      // By this point, decl is a fixed layout or its enclosing type is non-resilient.
      return true;
    }

    // If the type is computed and doesn't have a setter that's hidden from
    // the public, then external components can form the canonical key path
    // without our help.
    auto *setter = decl->getOpaqueAccessor(AccessorKind::Set);
    if (!setter)
      return true;

    if (setter->getFormalAccessScope(nullptr, true).isPublicOrPackage())
      return true;

    return false;
  }

  // A resilient module needs to handle binaries compiled against its older
  // versions. This means we have to be a bit more conservative, since in
  // earlier versions, a settable property may have withheld the setter,
  // or a fixed-layout type may not have been.
  // Without availability information, only get-only computed properties
  // can resiliently use trivial descriptors.
  return (!SGM.canStorageUseStoredKeyPathComponent(decl, expansion) &&
          !decl->supportsMutation());
}

void SILGenModule::tryEmitPropertyDescriptor(AbstractStorageDecl *decl) {
  auto descriptorContext = decl->getPropertyDescriptorGenericSignature();
  if (!descriptorContext)
    return;

  PrettyStackTraceDecl stackTrace("emitting property descriptor for", decl);

  Type baseTy;
  if (decl->getDeclContext()->isTypeContext()) {
    baseTy = decl->getDeclContext()->getSelfInterfaceType()
                 ->getReducedType(*descriptorContext);
    
    if (decl->isStatic()) {
      baseTy = MetatypeType::get(baseTy);
    }
  } else {
    // TODO: Global variables should eventually be referenceable as
    // key paths from (), viz. baseTy = TupleType::getEmpty(getASTContext());
    llvm_unreachable("should not export a property descriptor yet");
  }

  auto genericEnv = descriptorContext->getGenericEnvironment();
  unsigned baseOperand = 0;
  bool needsGenericContext = true;
  
  if (canStorageUseTrivialDescriptor(*this, decl)) {
    (void)SILProperty::create(M, /*serializedKind*/ 0, decl, std::nullopt);
    return;
  }
  
  SubstitutionMap subs;
  if (genericEnv) {
    // The substitutions are used when invoking the underlying accessors, so
    // we get these from the original declaration generic environment, even if
    // `getPropertyDescriptorGenericSignature` computed a different generic
    // environment, since the accessors will not need the extra Copyable or
    // Escapable requirements.
    subs = SubstitutionMap::get(decl->getInnermostDeclContext()
                                    ->getGenericSignatureOfContext(),
      genericEnv->getForwardingSubstitutionMap());
  }
  
  auto component = emitKeyPathComponentForDecl(SILLocation(decl),
                                               genericEnv,
                                               ResilienceExpansion::Maximal,
                                               baseOperand, needsGenericContext,
                                               subs, decl, {},
                                               baseTy->getCanonicalType(),
                                               M.getSwiftModule(),
                                               /*property descriptor*/ true);
  
  (void)SILProperty::create(M, /*serializedKind*/ 0, decl, component);
}

void SILGenModule::emitSourceFile(SourceFile *sf) {
  // Type-check the file if we haven't already.
  performTypeChecking(*sf);

  if (sf->isScriptMode()) {
    emitEntryPoint(sf);
  }

  {
    SmallVector<Decl *, 64> decls;
    sf->getTopLevelDeclsWithAuxiliaryDecls(decls);
    for (auto *D : decls)
      visit(D);
  }

  for (Decl *D : sf->getHoistedDecls()) {
    visit(D);
  }

  for (TypeDecl *TD : sf->getLocalTypeDecls())
    visit(TD);

  // If the source file contains an artificial main, emit the implicit
  // top-level code.
  if (auto *mainDecl = sf->getMainDecl()) {
    if (isa<FuncDecl>(mainDecl) &&
        static_cast<FuncDecl *>(mainDecl)->hasAsync()) {
      auto ref = SILDeclRef::getAsyncMainDeclEntryPoint(mainDecl);
      emitFunctionDefinition(ref, getFunction(ref, ForDefinition));
    }
    auto ref = SILDeclRef::getMainDeclEntryPoint(mainDecl);
    emitFunctionDefinition(ref, getFunction(ref, ForDefinition));
  }
}

void SILGenModule::emitSymbolSource(SymbolSource Source) {
  switch (Source.kind) {
  case SymbolSource::Kind::SIL: {
    auto ref = Source.getSILDeclRef();
    emitFunctionDefinition(ref, getFunction(ref, ForDefinition));
    break;
  }
  case SymbolSource::Kind::Global:
    addGlobalVariable(Source.getGlobal());
    break;
  case SymbolSource::Kind::IR:
    llvm_unreachable("Unimplemented: Emission of LinkEntities");
  case SymbolSource::Kind::Unknown:
  case SymbolSource::Kind::LinkerDirective:
    // Nothing to do
    break;
  }
}

/// The declaration whose body \p ref emits, for the entry points that
/// SILGenModule emits only if shouldEmitFunctionBody: the declaration's own
/// native entry points. Null for
///  - the entry points that SILGenModule synthesizes, such as a class's
///    allocator, and a native class's deallocator (an Objective-C-allocated
///    class's deallocator is -dealloc, gated by shouldEmitFunctionBody in
///    emitObjCAllocatorDestructor);
///  - the functions it makes from a declaration, which legacy's
///    emitAbstractFuncDecl emits whatever the gate says: the thunks of
///    @_cdecl, distributed, and back-deployed functions, and the
///    back-deployment fallback (legacy gates the fallback of a noncopyable
///    type's deinit, which the seeder gates itself);
///  - a derivative function, which SILGen only declares; and
///  - a reference without a declaration.
static AbstractFunctionDecl *getGatedBodyDecl(SILDeclRef ref) {
  if (!ref.hasDecl())
    return nullptr;
  if (ref.isThunk() || ref.isBackDeploymentFallback() ||
      ref.isAutoDiffDerivativeFunction())
    return nullptr;
  auto *afd = dyn_cast<AbstractFunctionDecl>(ref.getDecl());
  if (!afd)
    return nullptr;
  bool inClass = afd->getDeclContext()->getSelfClassDecl() != nullptr;
  switch (ref.kind) {
  case SILDeclRef::Kind::Func:
  case SILDeclRef::Kind::Initializer:
  case SILDeclRef::Kind::Destroyer:
    return afd;
  case SILDeclRef::Kind::Allocator: {
    // emitConstructor: a class's designated or @objc initializer gets an
    // allocating entry point even without a body.
    auto *ctor = cast<ConstructorDecl>(afd);
    if (inClass && (ctor->isDesignatedInit() || ctor->isObjC()))
      return nullptr;
    return afd;
  }
  case SILDeclRef::Kind::Deallocator: {
    // emitMoveOnlyDestructor: a noncopyable type's deinit is its deallocator.
    // A native class's deallocator is synthesized; an Objective-C-allocated
    // class's deallocator is -dealloc, gated by shouldEmitFunctionBody.
    if (auto *cd = afd->getDeclContext()->getSelfClassDecl())
      return usesObjCAllocator(cd) ? afd : nullptr;
    if (auto *cd = dyn_cast_or_null<ClassDecl>(
            afd->getDeclContext()->getImplementedObjCContext()))
      return usesObjCAllocator(cd) ? afd : nullptr;
    return afd;
  }
  default:
    return nullptr;
  }
}

/// Whether legacy leaves \p ref a declaration because the body it would emit
/// is missing: the declaration has none, like an @_silgen_name declaration of
/// a C function (D10), or its body was skipped
/// (-experimental-skip-non-inlinable-function-bodies). Ask hasBody() and
/// isBodySkipped(), not shouldEmitFunctionBody: under lazy type checking that
/// one type-checks the body, and every callee of a single root comes through
/// here.
static bool lacksBodyToEmit(SILDeclRef ref) {
  auto *afd = getGatedBodyDecl(ref);
  return afd && (!afd->hasBody() || afd->isBodySkipped());
}

bool SILGenModule::shouldEmitBodyOnDemand(SILDeclRef constant) {
  if (forcedFunctions.contains(constant))
    return true;
  auto *afd = getGatedBodyDecl(constant);
  bool emit = !afd || shouldEmitFunctionBody(afd);
  DEBUG_WITH_TYPE("silgen-requests", if (!emit) {
    llvm::dbgs() << "[declined] ";
    constant.print(llvm::dbgs());
    llvm::dbgs() << "\n";
  });
  return emit;
}

/// Whether a function referenced from an emitted body, or forced, is defined in
/// this unit: a function from one of the files being compiled, or a locally
/// synthesized thunk for an imported declaration.
static bool isEmittedHere(SILFunction *callee, SILDeclRef calleeRef,
                          ArrayRef<FileUnit *> filesToEmit) {
  // A global's accessor has a body only where emitGlobalInitialization ran
  // (it fills delayedGlobals): the seeder of the global's file. There the
  // seeder emits it at once, unless emitOrDelayFunction would delay it, as
  // legacy does at -O with an implicit private global (a private wrapped
  // property's backing storage); then a reference forces it, and the
  // coordinator emits it. Another primary's stays a declaration.
  if (calleeRef.kind == SILDeclRef::Kind::GlobalAccessor)
    return callee->getModule().getASTContext().getActiveSILGenModule()
        ->delayedGlobals.count(cast<VarDecl>(calleeRef.getDecl()));
  if (!calleeRef.hasDecl())
    return true;
  // Every unit that references a function that is emitted on demand
  // (isEmittedOnDemand) emits it, whichever file declares it: a witness thunk
  // of a conformance in another file references an enum case's constructor
  // (G-41), or the `_read` accessor that a `@_borrowed` requirement gives a
  // stored property.
  if (isEmittedOnDemand(callee->getModule(), calleeRef))
    return true;
  // The outermost file: a macro's expansion has a source file of its own.
  auto *sf =
      calleeRef.getDecl()->getDeclContext()->getOutermostParentSourceFile();
  if (!sf) {
    // No source file: skip cross-module/imported externals (no local body);
    // locally-synthesized thunks have a body, so fall through.
    return !callee->isExternalDeclaration() &&
           !callee->isAvailableExternally() && !callee->isAlreadyCanonical();
  }
  return llvm::is_contained(filesToEmit, sf) && !lacksBodyToEmit(calleeRef);
}

/// Whether \p dc belongs to a file being emitted. The outermost file: a
/// macro's expansion has a source file of its own.
static bool isInFilesToEmit(const DeclContext *dc,
                            ArrayRef<FileUnit *> filesToEmit) {
  auto *sf = dc ? dc->getOutermostParentSourceFile() : nullptr;
  return sf && llvm::is_contained(filesToEmit, sf);
}

/// The function among \p members whose source range \p contains accepts: a
/// method, or a method of a nested type. Accessors aren't roots.
static FuncDecl *
findOnDemandRootMember(IterableDeclContext *members,
                       llvm::function_ref<bool(Decl *)> contains) {
  for (auto *member : members->getMembers()) {
    if (!contains(member))
      continue;
    if (auto *fd = dyn_cast<FuncDecl>(member))
      return isa<AccessorDecl>(fd) ? nullptr : fd;
    if (auto *ntd = dyn_cast<NominalTypeDecl>(member))
      return findOnDemandRootMember(ntd, contains);
    return nullptr;
  }
  return nullptr;
}

/// The function that -sil-on-demand-root names in \p sf, or null. A SPEC of
/// LINE or LINE:COL selects the outermost function whose source range
/// contains that position: a top-level function, or a method of a top-level
/// type or extension. Any other SPEC is a top-level function's base name.
static FuncDecl *findOnDemandRoot(SourceFile &sf, StringRef spec) {
  auto &SM = sf.getASTContext().SourceMgr;
  auto [lineStr, colStr] = spec.split(':');
  unsigned line = 0, col = 0;
  bool byPosition = !lineStr.getAsInteger(10, line) && line > 0 &&
                    (colStr.empty() || !colStr.getAsInteger(10, col));

  // Whether the decl's range, attributes included, contains the position.
  auto contains = [&](Decl *D) {
    auto range = D->getSourceRangeIncludingAttrs();
    if (range.isInvalid())
      return false;
    auto start = SM.getPresumedLineAndColumnForLoc(range.Start);
    auto end = SM.getPresumedLineAndColumnForLoc(range.End);
    if (line < start.first || line > end.first)
      return false;
    if (col && line == start.first && col < start.second)
      return false;
    if (col && line == end.first && col > end.second)
      return false;
    return true;
  };

  for (auto *D : sf.getTopLevelDecls()) {
    if (!byPosition) {
      auto *fd = dyn_cast<FuncDecl>(D);
      if (fd && fd->getBaseIdentifier().str() == spec)
        return fd;
      continue;
    }
    if (!contains(D))
      continue;
    if (auto *fd = dyn_cast<FuncDecl>(D))
      return fd;
    if (auto *ntd = dyn_cast<NominalTypeDecl>(D))
      return findOnDemandRootMember(ntd, contains);
    if (auto *ed = dyn_cast<ExtensionDecl>(D))
      return findOnDemandRootMember(ed, contains);
    return nullptr;
  }
  return nullptr;
}

/// Whether \p ref is one of the -sil-on-demand-root \p roots, or is nested in
/// one: a closure or a local function, or their auxiliaries.
static bool isInRootScope(SILDeclRef ref, ArrayRef<const FuncDecl *> roots) {
  for (auto *dc = ref.getInnermostDeclContext(); dc; dc = dc->getParent())
    for (auto *root : roots)
      if (dc == static_cast<const DeclContext *>(root))
        return true;
  return false;
}

/// Scan a function body for function_ref instructions and add discovered
/// callees to the worklist if they need SILGen body emission and haven't
/// been resolved yet. With -sil-on-demand-root, only the \p roots' own
/// closures and local functions, and shared functions, which are emitted
/// wherever they're referenced; the root's other callees stay declarations.
static void discoverCallees(SILFunction *f,
                            std::deque<SILDeclRef> &worklist,
                            llvm::DenseSet<SILDeclRef> &resolved,
                            ArrayRef<FileUnit *> filesToEmit,
                            ArrayRef<const FuncDecl *> roots) {
  SmallVector<SILFunction *, 8> allRefs;
  SmallVector<SILDeclRef, 4> queued;

  for (auto &bb : *f) {
    for (auto &inst : bb) {
      auto *fri = dyn_cast<FunctionRefBaseInst>(&inst);
      if (!fri)
        continue;

      SILFunction *callee = fri->getInitiallyReferencedFunction();
      allRefs.push_back(callee);

      // Only queue functions created by SILGen that need body emission.
      // External declarations (stdlib, cross-module) are skipped.
      auto calleeRef = callee->getDeclRef();
      if (!calleeRef)
        continue;

      // Only emit functions from the files being compiled (primary files).
      // Functions from other modules (no parent source file) or from
      // non-primary files in the same module are skipped.
      if (!isEmittedHere(callee, calleeRef, filesToEmit))
        continue;
      if (!roots.empty() && !isInRootScope(calleeRef, roots) &&
          !hasSharedVisibility(calleeRef.getLinkage(ForDefinition)))
        continue;

      if (!resolved.count(calleeRef)) {
        worklist.push_back(calleeRef);
        queued.push_back(calleeRef);
      }
    }
  }

  DEBUG_WITH_TYPE("silgen-requests", {
    if (!allRefs.empty()) {
      llvm::dbgs() << "[body scan] found " << allRefs.size()
                   << " callee ref(s):";
      for (auto *callee : allRefs)
        llvm::dbgs() << " " << callee->getName();
      llvm::dbgs() << "\n";
    }
    if (!queued.empty()) {
      llvm::dbgs() << "[body scan] queued " << queued.size()
                   << " for worklist:";
      for (auto ref : queued) {
        llvm::dbgs() << " "; ref.print(llvm::dbgs());
      }
      llvm::dbgs() << "\n";
    }
  });
}

namespace {
/// The on-demand counterpart of SILGenModule::visit, SILGenType, and
/// SILGenExtension. It visits declarations and their members in the same
/// order, and for each function that legacy emission would emit, it routes the
/// auxiliaries through AuxiliaryDeclEmissionRequest and emits the body through
/// SILFunctionBodyRequest at once, so that functions are created in legacy's
/// order. The worklist then scans and canonicalizes each body.
///
/// After a type's members and an extension's, the witness tables of their
/// conformances, through SILWitnessTableRequest. Globals, static stored
/// properties, Objective-C entry points, @objcImplementation extensions, and
/// the entry points as SILGenModule emits them.
class OnDemandSeeder {
  Evaluator &evaluator;
  Lowering::SILGenModule &SGM;
  std::deque<SILDeclRef> &worklist;

public:
  OnDemandSeeder(Evaluator &evaluator, Lowering::SILGenModule &SGM,
                 std::deque<SILDeclRef> &worklist)
      : evaluator(evaluator), SGM(SGM), worklist(worklist) {}

  /// SILGenModule::visit, for a top-level declaration.
  void visitTopLevel(Decl *D) {
    if (SGM.shouldSkipDecl(D))
      return;
    if (auto *fd = dyn_cast<FuncDecl>(D))
      seedFunc(fd);
    else if (auto *ntd = dyn_cast<NominalTypeDecl>(D))
      seedNominal(ntd);
    else if (auto *ed = dyn_cast<ExtensionDecl>(D))
      seedExtension(ed);
    else if (auto *pbd = dyn_cast<PatternBindingDecl>(D))
      seedGlobalInitialization(pbd);
    else if (auto *vd = dyn_cast<VarDecl>(D))
      seedGlobalVar(vd);
  }

  /// SILGenModule::emitSourceFile's entry points: a script's top-level code,
  /// before the file's declarations, and an @main type's, after them.
  void seedScriptEntryPoint(SourceFile *sf) {
    if (!sf->isScriptMode() || SGM.getASTContext().SILOpts.SkipFunctionBodies !=
                                   FunctionBodySkipping::None)
      return;
    seedBody(SILDeclRef::getMainFileEntryPoint(sf), /*mayDelay=*/false);
  }
  void seedMainDeclEntryPoint(SourceFile *sf) {
    auto *mainDecl = sf->getMainDecl();
    if (!mainDecl)
      return;
    if (isa<FuncDecl>(mainDecl) && cast<FuncDecl>(mainDecl)->hasAsync())
      seedBody(SILDeclRef::getAsyncMainDeclEntryPoint(mainDecl),
               /*mayDelay=*/false);
    seedBody(SILDeclRef::getMainDeclEntryPoint(mainDecl), /*mayDelay=*/false);
  }

  /// -sil-on-demand-root: seed only \p root, a top-level function or a
  /// method, without its @objc thunk.
  void seedRoot(FuncDecl *root) {
    if (!SGM.shouldSkipDecl(root))
      seedFunc(root, /*includeObjCThunk=*/false);
  }

private:
  /// emitOrDelayFunction: emit the body now, in legacy's order, unless legacy
  /// would delay it until something references it.
  void seedBody(SILDeclRef ref, bool mayDelay = true) {
    if (mayDelay && SGM.delayFunctionOnDemand(ref)) {
      DEBUG_WITH_TYPE("silgen-requests", llvm::dbgs() << "[delayed] ";
                      ref.print(llvm::dbgs()); llvm::dbgs() << "\n");
      return;
    }
    (void)evaluateOrFatal(evaluator, SILFunctionBodyRequest{ref});
    worklist.push_back(ref);
    DEBUG_WITH_TYPE("silgen-requests", llvm::dbgs() << "[worklist] seed: ";
                    ref.print(llvm::dbgs()); llvm::dbgs() << "\n");
  }

  void seedAuxiliaries(ValueDecl *decl) {
    DEBUG_WITH_TYPE("silgen-requests",
                    llvm::dbgs() << "[emit auxiliary declarations] ";
                    decl->getName().print(llvm::dbgs()); llvm::dbgs() << "\n");
    (void)evaluateOrDefault(evaluator, AuxiliaryDeclEmissionRequest{decl}, {});
  }

  /// SILGenModule::emitObjCMethodThunk.
  void seedObjCMethodThunk(FuncDecl *fd) {
    if (!SGM.requiresObjCMethodEntryPoint(fd) ||
        isa<ProtocolDecl>(fd->getDeclContext()))
      return;
    auto thunk = SILDeclRef(fd).asForeign();
    if (SGM.hasFunction(thunk))
      return;
    seedBody(thunk, /*mayDelay=*/false);
  }

  /// SILGenModule::emitObjCConstructorThunk.
  void seedObjCConstructorThunk(ConstructorDecl *cd) {
    if (!SGM.requiresObjCMethodEntryPoint(cd) ||
        isa<ProtocolDecl>(cd->getDeclContext()))
      return;
    auto thunk = SILDeclRef(cd, SILDeclRef::Kind::Initializer).asForeign();
    if (SGM.hasFunction(thunk))
      return;
    seedBody(thunk, /*mayDelay=*/false);
  }

  /// SILGenModule::emitObjCDestructorThunk.
  void seedObjCDestructorThunk(DestructorDecl *dd) {
    auto thunk = SILDeclRef(dd, SILDeclRef::Kind::Deallocator).asForeign();
    if (SGM.hasFunction(thunk))
      return;
    seedBody(thunk, /*mayDelay=*/false);
  }

  /// SILGenModule::emitObjCPropertyMethodThunks.
  void seedObjCPropertyMethodThunks(AbstractStorageDecl *asd) {
    if (!asd->isObjC() || isa<ProtocolDecl>(asd->getDeclContext()))
      return;
    auto *getter = asd->getOpaqueAccessor(AccessorKind::Get);
    if (!getter || !SGM.requiresObjCMethodEntryPoint(getter))
      return;
    auto getterRef = SILDeclRef(getter, SILDeclRef::Kind::Func).asForeign();
    if (SGM.hasFunction(getterRef))
      return;
    seedBody(getterRef, /*mayDelay=*/false);
    if (!asd->isSettable(asd->getDeclContext()))
      return;
    auto *setter = asd->getOpaqueAccessor(AccessorKind::Set);
    if (SGM.shouldSkipDecl(setter))
      return;
    auto setterRef = SILDeclRef(setter, SILDeclRef::Kind::Func).asForeign();
    seedBody(setterRef, /*mayDelay=*/false);
  }

  /// SILGenModule::emitFunction, plus visitFuncDecl's @objc thunk.
  void seedFunc(FuncDecl *fd, bool includeObjCThunk = true) {
    // A body-less '@specialized' declaration has no body to emit; legacy
    // prepares the imported bodies it names, which on demand doesn't do.
    if (SpecializedAttr::isSpecializationDeclaration(fd))
      return;
    seedAuxiliaries(fd);
    if (shouldEmitFunctionBody(fd)) {
      // Match the legacy emitFunction prologue.
      SGM.M.Types.setCaptureTypeExpansionContext(SILDeclRef(fd), SGM.M);
      seedBody(SILDeclRef(fd, fd->hasOnlyCEntryPoint()));
    }
    if (includeObjCThunk)
      seedObjCMethodThunk(fd);
  }

  /// SILGenModule::emitConstructor, plus visitConstructorDecl's @objc thunk.
  void seedConstructor(ConstructorDecl *cd) {
    if (SpecializedAttr::isSpecializationDeclaration(cd))
      return;
    seedAuxiliaries(cd);
    if (isa<ProtocolDecl>(cd->getDeclContext()))
      return;
    if (cd->getDeclContext()->getSelfClassDecl() &&
        (cd->isDesignatedInit() || cd->isObjC())) {
      seedBody(SILDeclRef(cd, SILDeclRef::Kind::Allocator));
      if (shouldEmitFunctionBody(cd))
        seedBody(SILDeclRef(cd, SILDeclRef::Kind::Initializer));
    } else if (shouldEmitFunctionBody(cd)) {
      seedBody(SILDeclRef(cd));
    }
    seedObjCConstructorThunk(cd);
  }

  /// SILGenModule::emitDestructor, including emitObjCAllocatorDestructor.
  void seedClassDestructor(ClassDecl *cd, DestructorDecl *dd) {
    seedAuxiliaries(dd);
    if (SGM.requiresIVarDestroyer(cd))
      seedBody(SILDeclRef(cd, SILDeclRef::Kind::IVarDestroyer),
               /*mayDelay=*/false);
    if (usesObjCAllocator(cd)) {
      const bool isActorIsolated = needsIsolatingDestructor(dd);
      if (dd->hasBody() && !dd->isBodySkipped() && isActorIsolated)
        seedBody(SILDeclRef(dd, SILDeclRef::Kind::IsolatedDeallocator),
                 /*mayDelay=*/false);
      if (shouldEmitFunctionBody(dd)) {
        seedBody(SILDeclRef(dd, SILDeclRef::Kind::Deallocator),
                 /*mayDelay=*/false);
        if (!dd->getBody()->empty() || isActorIsolated)
          seedObjCDestructorThunk(dd);
      }
      if (requiresIVarInitialization(SGM, cd))
        seedBody(SILDeclRef(cd, SILDeclRef::Kind::IVarInitializer).asForeign(),
                 /*mayDelay=*/false);
      if (SGM.hasNonTrivialIVars(cd))
        seedBody(SILDeclRef(cd, SILDeclRef::Kind::IVarDestroyer).asForeign(),
                 /*mayDelay=*/false);
      return;
    }
    if (shouldEmitFunctionBody(dd))
      seedBody(SILDeclRef(dd, SILDeclRef::Kind::Destroyer),
               /*mayDelay=*/false);
    if (needsIsolatingDestructor(dd))
      seedBody(SILDeclRef(dd, SILDeclRef::Kind::IsolatedDeallocator),
               /*mayDelay=*/false);
    seedBody(SILDeclRef(dd, SILDeclRef::Kind::Deallocator),
             /*mayDelay=*/false);
  }

  /// SILGenModule::emitMoveOnlyDestructor.
  void seedMoveOnlyDestructor(DestructorDecl *dd) {
    seedAuxiliaries(dd);
    if (!shouldEmitFunctionBody(dd))
      return;
    // Legacy emits the deallocator without the delay heuristic.
    SILDeclRef deallocator(dd, SILDeclRef::Kind::Deallocator);
    seedBody(deallocator, /*mayDelay=*/false);
    if (dd->isBackDeployed())
      seedBody(deallocator.asBackDeploymentKind(
                   SILDeclRef::BackDeploymentKind::Fallback),
               /*mayDelay=*/false);
  }

  /// SILGenType::visitAbstractStorageDecl and
  /// SILGenExtension::visitAbstractStorageDecl.
  void seedStorage(AbstractStorageDecl *asd, bool inExtension) {
    seedObjCPropertyMethodThunks(asd);
    SGM.tryEmitPropertyDescriptor(asd);
    SGM.visitEmittedAccessors(asd, [&](AccessorDecl *accessor) {
      if (inExtension && skipDynamicReplacementAccessor(accessor))
        return;
      seedFunc(accessor);
    });
  }

  /// SILGenExtension::visitFuncDecl: in an extension, a dynamic replacement
  /// of didSet or willSet emits only those accessors; there is no storage.
  static bool skipDynamicReplacementAccessor(AccessorDecl *accessor) {
    auto *storage = accessor->getStorage();
    return storage->hasDidSetOrWillSetDynamicReplacement() &&
           isa<ExtensionDecl>(storage->getDeclContext()) &&
           accessor != storage->getParsedAccessor(AccessorKind::WillSet) &&
           accessor != storage->getParsedAccessor(AccessorKind::DidSet);
  }

  /// SILGenModule::visitPatternBindingDecl, and a static property's in
  /// SILGenType and SILGenExtension: the once-token, the lazy initializer, and
  /// the accessors (emitGlobalInitialization).
  void seedGlobalInitialization(PatternBindingDecl *pbd) {
    for (auto i : range(pbd->getNumPatternEntries()))
      if (pbd->getExecutableInit(i))
        SGM.emitGlobalInitialization(pbd, i);
  }

  /// SILGenModule::visitVarDecl: the global, then its accessors and property
  /// descriptor. A static stored property's are the same steps
  /// (emitTypeMemberGlobalVariable, visitAccessors, tryEmitPropertyDescriptor).
  void seedGlobalVar(VarDecl *vd) {
    if (vd->hasStorage())
      SGM.addGlobalVariable(vd);
    SGM.visitEmittedAccessors(
        vd, [&](AccessorDecl *accessor) { seedFunc(accessor); });
    SGM.tryEmitPropertyDescriptor(vd);
  }

  /// SILGenType::visitVarDecl and SILGenExtension::visitVarDecl.
  void seedVar(VarDecl *vd, bool inExtension) {
    if (inExtension) {
      if (vd->hasStorage() && !vd->isStatic()) {
        // A non-static stored property of an @_objcImplementation extension
        // acts as a stored property of the implemented class.
        auto *ed = cast<ExtensionDecl>(vd->getDeclContext());
        if (isa_and_nonnull<ClassDecl>(ed->getImplementedObjCDecl())) {
          seedVar(vd, /*inExtension=*/false);
          return;
        }
      }
      // A stored property of an extension is static, so a global variable,
      // unless it is a dynamic replacement of didSet or willSet.
      if (vd->hasStorage() && !vd->hasDidSetOrWillSetDynamicReplacement()) {
        seedGlobalVar(vd);
        return;
      }
      seedStorage(vd, inExtension);
      return;
    }
    // A static stored property is a global variable.
    if (vd->isStatic() && vd->hasStorage()) {
      seedGlobalVar(vd);
      return;
    }
    auto initInfo = vd->getPropertyWrapperInitializerInfo();
    if (initInfo.hasInitFromWrappedValue() && !vd->isStatic()) {
      // SILGenModule::emitPropertyWrapperBackingInitializer and
      // emitPropertyWrappedFieldInitAccessor.
      if (!SGM.M.getOptions().SkipNonExportableDecls) {
        seedBody(SILDeclRef(
            vd, SILDeclRef::Kind::PropertyWrapperBackingInitializer));
        if (initInfo.hasInitFromProjectedValue())
          seedBody(SILDeclRef(
              vd, SILDeclRef::Kind::PropertyWrapperInitFromProjectedValue));
      }
      seedBody(
          SILDeclRef(vd, SILDeclRef::Kind::PropertyWrappedFieldInitAccessor));
    }
    seedStorage(vd, inExtension);
  }

  /// SILGenType::visitSubscriptDecl.
  void seedSubscript(SubscriptDecl *sd, bool inExtension) {
    seedAuxiliaries(sd);
    seedStorage(sd, inExtension);
  }

  /// SILGenType::visitPatternBindingDecl, for a struct or an enum.
  void seedPatternBinding(PatternBindingDecl *pbd) {
    // A static property's initializer belongs to a global variable.
    if (pbd->isStatic()) {
      seedGlobalInitialization(pbd);
      return;
    }
    for (auto i : range(pbd->getNumPatternEntries())) {
      if (!pbd->getExecutableInit(i))
        continue;
      // SILGenModule::emitStoredPropertyInitialization.
      if (SGM.M.getOptions().SkipNonExportableDecls &&
          !pbd->getAnchoringVarDecl(i)->isInitExposedToClients())
        continue;
      if (!pbd->getCheckedAndContextualizedExecutableInit(i))
        continue;
      seedBody(SILDeclRef(pbd->getAnchoringVarDecl(i),
                          SILDeclRef::Kind::StoredPropertyInitializer));
    }
  }

  /// A member of a struct, an enum, or a class, or of an extension of one.
  void seedMember(Decl *member, bool isClass, bool inExtension) {
    (void)isClass;
    if (SGM.shouldSkipDecl(member))
      return;
    if (auto *ntd = dyn_cast<NominalTypeDecl>(member)) {
      seedNominal(ntd);
      return;
    }
    if (auto *fd = dyn_cast<FuncDecl>(member)) {
      seedFunc(fd);
    } else if (auto *cd = dyn_cast<ConstructorDecl>(member)) {
      seedConstructor(cd);
    } else if (auto *dd = dyn_cast<DestructorDecl>(member)) {
      if (auto *classDecl = dd->getDeclContext()->getSelfClassDecl())
        seedClassDestructor(classDecl, dd);
      else if (auto *objcClass = dyn_cast_or_null<ClassDecl>(
                   dd->getDeclContext()->getImplementedObjCContext()))
        seedClassDestructor(objcClass, dd);
      else if (!dd->getDeclContext()->getSelfNominalTypeDecl()->canBeCopyable())
        seedMoveOnlyDestructor(dd);
    } else if (auto *vd = dyn_cast<VarDecl>(member)) {
      seedVar(vd, inExtension);
    } else if (auto *sd = dyn_cast<SubscriptDecl>(member)) {
      seedSubscript(sd, inExtension);
    } else if (auto *pbd = dyn_cast<PatternBindingDecl>(member)) {
      // SILGenExtension::visitPatternBindingDecl: static initializers, plus
      // non-static stored-property initializers in @objcImplementation.
      if (!inExtension)
        seedPatternBinding(pbd);
      else if (pbd->isStatic())
        seedGlobalInitialization(pbd);
      else if (cast<ExtensionDecl>(pbd->getDeclContext())
                   ->isObjCImplementation())
        seedPatternBinding(pbd);
    } else if (auto *eed = dyn_cast<EnumElementDecl>(member)) {
      // SILGenType::visitEnumElementDecl: the payload's argument generators.
      // The constructor function itself is emitted where it is referenced.
      if (eed->hasAssociatedValues())
        seedAuxiliaries(eed);
    }
  }

  /// SILGenType::emitType.
  void seedNominal(NominalTypeDecl *ntd) {
    // First, as legacy does for every nominal type: the conformances that the
    // type (for a protocol, its requirement signature) uses and that are
    // synthesized lazily, such as the Clang importer's.
    SGM.emitLazyConformancesForType(ntd);
    // A protocol's tables, as legacy emits them.
    if (auto *proto = dyn_cast<ProtocolDecl>(ntd)) {
      SGM.emitProtocolTables(proto);
      return;
    }
    bool isClass = isa<ClassDecl>(ntd);
    for (Decl *member : ntd->getABIMembers())
      seedMember(member, isClass, /*inExtension=*/false);
    // After a class's members, its vtable, and a resilient class's default
    // override table.
    if (auto *cd = dyn_cast<ClassDecl>(ntd); cd && !cd->hasClangNode()) {
      (void)evaluateOrFatal(evaluator, SILVTableRequest{cd});
      if (cd->isResilient()) {
        auto *sf = cd->getParentSourceFile();
        if (!sf || sf->Kind != SourceFileKind::Interface)
          SGM.emitDefaultOverrideTable(cd);
      }
    }
    if (!isClass && !ntd->canBeCopyable()) {
      SGM.emitNonCopyableTypeDeinitTable(ntd);
      SGM.recordNonCopyableTypeWithEmittedMetadata(ntd);
    }
    seedWitnessTables(
        ntd->getLocalConformances(ConformanceLookupKind::NonInherited));
  }

  /// The witness tables of the conformances that a type or an extension
  /// declares, as SILGenType::emitType and SILGenExtension::emitExtension
  /// emit them.
  void seedWitnessTables(ArrayRef<ProtocolConformance *> conformances) {
    for (auto *conformance : conformances)
      if (auto *normal = dyn_cast<NormalProtocolConformance>(conformance))
        (void)evaluateOrFatal(evaluator, SILWitnessTableRequest{normal});
  }

  /// SILGenExtension::emitExtension.
  void seedExtension(ExtensionDecl *ed) {
    auto *nominal = ed->getExtendedNominal();
    if (!nominal)
      return;
    bool isClass = isa<ClassDecl>(nominal);
    for (Decl *member : ed->getABIMembers())
      seedMember(member, isClass, /*inExtension=*/true);
    // Main-interface @_objcImplementation extension whose class has a
    // synthesized destructor parented on the imported ClassDecl.
    if (auto *cd = dyn_cast_or_null<ClassDecl>(ed->getImplementedObjCDecl())) {
      auto *dd = cd->getDestructor();
      if (dd->getDeclContext() == cd && !SGM.shouldSkipDecl(dd))
        seedClassDestructor(cd, dd);
    }
    // A protocol extension declares no conformance with a table.
    if (!isa<ProtocolDecl>(nominal))
      seedWitnessTables(ed->getLocalConformances(ConformanceLookupKind::All));
  }
};
} // end anonymous namespace

/// Queue the functions that a reference forced since the last call: delayed
/// functions (SILGenModule::delayFunctionOnDemand) and enum case
/// constructors of this unit. Most are also found by the body scan; this
/// catches those referenced from a body that isn't scanned, such as a witness
/// thunk.
static void queueForcedFunctions(Lowering::SILGenModule &SGM,
                                 std::deque<SILDeclRef> &worklist,
                                 llvm::DenseSet<SILDeclRef> &resolved,
                                 ArrayRef<FileUnit *> filesToEmit,
                                 ArrayRef<const FuncDecl *> roots) {
  while (!SGM.pendingForcedFunctions.empty()) {
    auto ref = SGM.pendingForcedFunctions.front();
    SGM.pendingForcedFunctions.pop_front();
    auto *f = SGM.emittedFunctions.lookup(ref);
    if (!f || resolved.count(ref) || !isEmittedHere(f, ref, filesToEmit))
      continue;
    if (!roots.empty() && !isInRootScope(ref, roots) &&
        !hasSharedVisibility(ref.getLinkage(ForDefinition)))
      continue;
    worklist.push_back(ref);
  }
}

/// Request-based emission path for demand-driven SIL generation.
/// Type-checks each source file, then processes functions via a body-scan
/// worklist: for each function, fire SILFunctionBodyRequest (to get the
/// raw body), scan it for function_ref instructions to discover callees,
/// then fire CanonicalSILFunctionRequest (to run the mandatory pipeline).
/// After all functions are canonicalized, sets the module-level flags
/// so the legacy pipeline (runSILDiagnosticPasses) is a no-op.
namespace {
/// Counts the errors diagnosed while lowering on demand
/// (SILGenModule::onDemandErrorCount).
class OnDemandErrorCounter final : public DiagnosticConsumer {
  SILGenModule &SGM;

public:
  explicit OnDemandErrorCounter(SILGenModule &SGM) : SGM(SGM) {}

  void handleDiagnostic(SourceManager &, const DiagnosticInfo &info) override {
    if (info.Kind == DiagnosticKind::Error)
      ++SGM.onDemandErrorCount;
  }
};
} // end anonymous namespace

static void emitOnDemandViaRequests(Evaluator &evaluator,
                                    ASTLoweringDescriptor desc,
                                    Lowering::SILGenModule &SGM) {
  std::deque<SILDeclRef> worklist;
  llvm::DenseSet<SILDeclRef> resolved;

  // Seed the worklist from the top-level declarations, in legacy order: for
  // each function, AuxiliaryDeclEmissionRequest routes the auxiliary
  // emissions (default args, @_cdecl thunks, @backDeployed variants,
  // @derivative witnesses, etc.) through the request system, then the raw
  // body is emitted and its SILDeclRef queued. Nominal types and extensions
  // seed their members the same way.
  //
  // With -sil-on-demand-root, seed only the function it names. Under
  // -experimental-lazy-typecheck, performTypeChecking does nothing, and
  // seeding a function type-checks its body, so only the root's body is
  // type-checked, and only what it uses besides.
  OnDemandSeeder seeder(evaluator, SGM, worklist);
  StringRef rootSpec = SILGenOnDemandRoot;
  llvm::SmallVector<const FuncDecl *, 2> roots;
  // The seeder emits a class's members before its vtable, and a function or
  // thunk that one of them creates (a default-argument generator, a key path
  // accessor of a property descriptor, and so on) may call a method that the
  // mandatory inliner devirtualizes against vtables built later (D12, D25).
  // Legacy runs every pipeline after all of SILGen, so defer canonicalization
  // until seeding ends.
  SGM.deferCanonicalization = true;
  for (auto file : desc.getFilesToEmit()) {
    if (auto *sf = dyn_cast<SourceFile>(file)) {
      performTypeChecking(*sf);
      if (rootSpec.empty()) {
        // As SILGenModule::emitSourceFile: with their auxiliary declarations,
        // such as the extension that a macro attached to a type adds, and
        // its conformances. A script's entry point comes first.
        seeder.seedScriptEntryPoint(sf);
        SmallVector<Decl *, 64> decls;
        sf->getTopLevelDeclsWithAuxiliaryDecls(decls);
        for (auto *D : decls)
          seeder.visitTopLevel(D);
        // SILGenModule::emitSourceFile's local types, after the top-level
        // declarations. Legacy visits the hoisted declarations in between;
        // the seeder doesn't.
        for (TypeDecl *TD : sf->getLocalTypeDecls()) {
          if (TD->getDeclContext()->getInnermostSkippedFunctionContext())
            continue;
          seeder.visitTopLevel(TD);
        }
        seeder.seedMainDeclEntryPoint(sf);
      } else if (auto *root = findOnDemandRoot(*sf, rootSpec)) {
        roots.push_back(root);
        seeder.seedRoot(root);
      }
    }
  }
  if (!rootSpec.empty() && roots.empty()) {
    SGM.deferCanonicalization = false;
    SGM.getASTContext().Diags.diagnose(
        SourceLoc(), diag::error_invalid_arg_value, "-sil-on-demand-root",
        rootSpec);
    return;
  }
  DEBUG_WITH_TYPE("silgen-requests",
                  llvm::dbgs() << "[seeding complete]\n");
  // Seeding emitted every top-level body. Legacy runs no SIL pass once
  // SILGen has reported an error, so in whole-file lowering neither does on
  // demand. Single-root lowering diagnoses its root whatever else failed, and
  // decides per component (diagnoseClosureComponent).
  if (rootSpec.empty() && SGM.onDemandErrorCount != 0)
    SGM.skipOnDemandDiagnostics = true;
  // The tables of the conformances that seeding used, before the functions
  // deferred while seeding are canonicalized: a thunk's linker needs the
  // table of a synthesized conformance it uses. Then queue what the seeds and
  // the witness thunks forced.
  SGM.emitPendingConformancesOnDemand();
  queueForcedFunctions(SGM, worklist, resolved, desc.getFilesToEmit(), roots);

  // Process the worklist. The body scan finds only functions that a
  // function_ref names. A function that a body emits but nothing references,
  // such as a local function that is never called, is left out, and the
  // terminal commitStage would advance its raw body unchecked. Legacy runs
  // the mandatory pipeline on every function, so each time the worklist
  // drains, queue every definition from the files being emitted that hasn't
  // advanced, until none is left.
  auto filesToEmit = desc.getFilesToEmit();
  do {
    while (!worklist.empty()) {
      auto ref = worklist.front();
      worklist.pop_front();
      if (!resolved.insert(ref).second)
        continue;

      DEBUG_WITH_TYPE("silgen-requests",
                      llvm::dbgs() << "\n[worklist] processing: ";
                      ref.print(llvm::dbgs()); llvm::dbgs() << "\n");

      // Step A: Emit the raw body.
      auto *f = evaluateOrFatal(evaluator, SILFunctionBodyRequest{ref});

      // Step B: Discover callees by scanning the raw body.
      discoverCallees(f, worklist, resolved, filesToEmit, roots);

      // Step C: Canonicalize (body request cache-hits; pipelines run).
      // evaluateOrDefault a cyclic @_transparent / @inline(__always) chain at
      // the top level is diagnosed by the evaluator via
      // CanonicalSILFunctionRequest::diagnoseCycle and the outer request
      // returns its default.
      (void)evaluateOrDefault(evaluator,
                              CanonicalSILFunctionRequest{ref}, nullptr);

      // Drain conformances discovered during body emission.
      SGM.emitPendingConformancesOnDemand();
      queueForcedFunctions(SGM, worklist, resolved, filesToEmit, roots);
    }
    for (auto &f : SGM.M) {
      auto ref = f.getDeclRef();
      // A component left undiagnosed after a SILGen error is done as well.
      if (!ref || f.empty() || f.isAlreadyCanonical() || resolved.count(ref) ||
          SGM.undiagnosedFunctions.count(&f))
        continue;
      // Ask the SILDeclRef, not the function: a function's DeclContext comes
      // from its debug scope, which for a default argument generator is an
      // expression with no DeclContext.
      if (isInFilesToEmit(ref.getInnermostDeclContext(), filesToEmit)) {
        DEBUG_WITH_TYPE("silgen-requests", llvm::dbgs() << "[sweep] ";
                        ref.print(llvm::dbgs()); llvm::dbgs() << "\n");
        worklist.push_back(ref);
      }
    }
  } while (!worklist.empty());

  // Single-root lowering: the tables of the conformances that the emitted
  // code uses, among those that its files declare. A table's entries use more
  // (a base protocol's, an associated conformance's), and canonicalizing a
  // thunk can emit a body that uses more, so repeat until none is new. The
  // witnesses outside the root's scope stay declarations (below).
  if (!roots.empty()) {
    size_t done = 0;
    while (done < SGM.rootUsedConformances.size()) {
      SGM.deferCanonicalization = true;
      for (; done < SGM.rootUsedConformances.size(); ++done) {
        auto *normal = SGM.rootUsedConformances[done];
        if (isInFilesToEmit(normal->getDeclContext(), filesToEmit))
          (void)evaluateOrFatal(evaluator, SILWitnessTableRequest{normal});
      }
      SGM.emitPendingConformancesOnDemand();
    }

    // A root leaves the other functions of its files that it references
    // unemitted. Each is a declaration, and the verifier requires a
    // declaration to be available externally: their definitions belong to
    // compilations that lower them.
    for (auto &f : SGM.M) {
      auto linkage = f.getLinkage();
      if (!f.empty() || isAvailableExternally(linkage) ||
          hasSharedVisibility(linkage))
        continue;
      auto ref = f.getDeclRef();
      if (!ref || !isInFilesToEmit(ref.getInnermostDeclContext(), filesToEmit))
        continue;
      f.setLinkage(linkage == SILLinkage::Private
                       ? SILLinkage::HiddenExternal
                       : addExternalToLinkage(linkage));
    }
  }

  ASSERT(SGM.deferredCanonicalRefs.empty() &&
         SGM.deferredSynthesizedFunctions.empty() &&
         "deferred canonicalization queues not drained before stripping");

  // Strip bodies from cross-primary functions that were SILGen'd on demand
  // for @_transparent inlining. These functions have definition linkage
  // (hidden) but should not produce symbols in this compilation unit; the
  // real definition is emitted when their source file is the primary.
  // Convert them back to hidden_external declarations.
  //
  // Match the files-we're-emitting check that `discoverCallees` uses:
  // membership in `desc.getFilesToEmit()`. `SourceFile::isPrimary()` does
  // not work here because it returns false under whole-module compilation,
  // which would strip every body.
  for (auto &f : SGM.M) {
    if (f.empty() || isAvailableExternally(f.getLinkage()))
      continue;
    // Only a function with a SILDeclRef is emitted for another primary. A
    // synthesized function, such as a witness thunk, belongs to the unit
    // that made it, although its DeclContext, which comes from its debug
    // scope, can be its witness's, in another file. And a function that is
    // emitted on demand (isEmittedOnDemand) is emitted into every unit that
    // references it, as on the legacy path.
    auto ref = f.getDeclRef();
    if (!ref)
      continue;
    auto *dc = f.getDeclContext();
    auto *sf = dc ? dc->getOutermostParentSourceFile() : nullptr;
    if (!sf || llvm::is_contained(filesToEmit, sf) ||
        isEmittedOnDemand(SGM.M, ref))
      continue;
    // A private function, such as a closure of a @_transparent body that was
    // inlined here, has no symbol that another object can resolve: its
    // file's unit emits it as a local symbol. Keep this unit's own copy.
    if (f.getLinkage() == SILLinkage::Private)
      continue;
    f.convertToDeclaration();
    f.setLinkage(SILLinkage::HiddenExternal);
  }

  // Commit the floor, so the legacy runSILGenPasses and runSILDiagnosticPasses,
  // which skip a module that hasCommittedCanonical(), become no-ops. This is a
  // second commit point beside runSILDiagnosticPasses: it also advances any
  // function the request chain did not canonicalize. A component left
  // undiagnosed after a SILGen error stays raw, as legacy leaves the whole
  // module when the frontend stops after SILGen errors.
  if (SGM.undiagnosedFunctions.empty())
    SGM.M.commitStage(SILStage::Canonical);
}

/// Whether \p desc lowers a module interface: an implicit module build, or
/// -compile-module-from-interface.
static bool lowersModuleInterface(const ASTLoweringDescriptor &desc) {
  return llvm::any_of(desc.getFilesToEmit(), [](const FileUnit *file) {
    auto *sf = dyn_cast<SourceFile>(file);
    return sf && sf->Kind == SourceFileKind::Interface;
  });
}

std::unique_ptr<SILModule>
ASTLoweringRequest::evaluate(Evaluator &evaluator,
                             ASTLoweringDescriptor desc) const {
  // The SILGen zone's cached results are valid for one lowering only: they
  // point into the SILModule built below, or stand for emission into it.
  // In batch mode, each primary file gets its own ASTLoweringRequest and
  // SILModule, but all share one evaluator, and the previous primary's module
  // is destroyed by now. Start from an empty zone. Clearing on entry, not on
  // exit, keeps the last lowering's entries for -analyze-request-evaluator.
  evaluator.clearCachedOutputs(Zone::SILGen);

  // If we have a .sil file to parse, defer to the parsing request.
  if (desc.getSourceFileToParse()) {
    return evaluateOrFatal(evaluator, ParseSILModuleRequest{desc});
  }

  auto silMod = SILModule::createEmptyModule(desc.context, desc.conv,
                                             desc.opts, desc.irgenOptions);

  auto &ctx = silMod->getASTContext();
  FrontendStatsTracer tracer(ctx.Stats, "SILGen",
                             /*IsIncrementalBuildEvent=*/true);

  // If all function bodies are being skipped there's no reason to do any
  // SIL generation.
  if (desc.opts.SkipFunctionBodies == FunctionBodySkipping::All)
    return silMod;

  // Skip emitting SIL if there's been any compilation errors
  if (ctx.hadError() &&
      ctx.LangOpts.AllowModuleWithCompilerErrors)
    return silMod;

  // -Xllvm options are process-wide, so a module that this process builds
  // from its interface (an implicit module build) sees
  // -sil-on-demand-emission too. Lower an interface the legacy way: the
  // coordinator doesn't emit all of a module (witness tables, protocols,
  // globals), and the module cache keeps the module for later compiles.
  bool onDemand = SILGenOnDemandEmission && !lowersModuleInterface(desc);

  // Under -enable-lifetime-resolution, the SILGen pipeline runs a module pass,
  // MandatoryAllocBoxToStack, which CleanedSILFunctionRequest can't run on one
  // function and which has no per-function equivalent yet (D3).
  if (onDemand && desc.opts.EnableLifetimeResolution) {
    ctx.Diags.diagnose(SourceLoc(), diag::error_invalid_arg_combination,
                       "-sil-on-demand-emission",
                       "-enable-lifetime-resolution");
    return silMod;
  }

  SILGenModule SGM(*silMod, silMod->getSwiftModule());
  SGM.emittingOnDemand = onDemand;
  ActiveSILGenModuleScope activeScope(ctx, SGM);
  // The frontend stops after SILGen errors unless it may emit a module with
  // errors, and then legacy runs the passes anyway; so count errors only
  // when it stops.
  bool countErrors = onDemand && !ctx.LangOpts.AllowModuleWithCompilerErrors;
  OnDemandErrorCounter errorCounter(SGM);
  if (countErrors)
    ctx.Diags.addConsumer(errorCounter);
  SWIFT_DEFER {
    if (countErrors)
      ctx.Diags.removeConsumer(errorCounter);
  };

  // Emit a specific set of SILDeclRefs if needed.
  if (auto Sources = desc.SourcesToEmit) {
    if (onDemand)
      SGM.deferCanonicalization = true;
    for (auto Source : *Sources)
      SGM.emitSymbolSource(std::move(Source));
    if (onDemand)
      SGM.emitPendingConformancesOnDemand();
  }

  if (onDemand) {
    emitOnDemandViaRequests(evaluator, desc, SGM);
  } else {
    // Emit any whole-files needed.
    for (auto file : desc.getFilesToEmit()) {
      if (auto *nextSF = dyn_cast<SourceFile>(file))
        SGM.emitSourceFile(nextSF);
    }

    // Also make sure to process any intermediate files that may contain SIL.
    bool shouldDeserialize =
        llvm::any_of(desc.getFilesToEmit(), [](const FileUnit *File) -> bool {
          return isa<SerializedASTFile>(File);
        });
    if (shouldDeserialize) {
      auto *primary = dyn_cast<FileUnit *>(desc.context);
      auto recordedFloor = silMod->getSILLoader()->getAllForModule(
          silMod->getSwiftModule()->getName(), primary);

      // A SIB records the stage floor its producing compilation committed to.
      // That floor is the module's only when SIBs are all that is being
      // lowered: SIL generated from source above is raw, and the floor must
      // stay Raw for the mandatory pipeline to run over it. Among several SIBs
      // the lowest floor wins, so a raw SIB still gets the mandatory pipeline
      // next to a canonical one. Either way, each deserialized function keeps
      // the stage recorded for it.
      bool generatedFromSource =
          desc.SourcesToEmit.has_value() ||
          llvm::any_of(desc.getFilesToEmit(),
                       [](const FileUnit *File) -> bool {
                         return isa<SourceFile>(File);
                       });
      if (recordedFloor && !generatedFromSource &&
          *recordedFloor > silMod->getStageFloor())
        silMod->commitStage(*recordedFloor);
    }

    // Emit any delayed definitions that were forced.
    // Emitting these may in turn force more definitions, so we have to take
    // care to keep pumping the queues.
    while (!SGM.pendingForcedFunctions.empty()
           || !SGM.pendingConformances.empty()) {
      while (!SGM.pendingForcedFunctions.empty()) {
        auto &front = SGM.pendingForcedFunctions.front();
        SGM.emitFunctionDefinition(
            front, SGM.getEmittedFunction(front, ForDefinition));
        SGM.pendingForcedFunctions.pop_front();
      }
      SGM.emitPendingConformances();
    }
  }

  // runSILGenPasses clears the pass-notification flags that SIL construction
  // sets (needBreakInfiniteLoops, needCompleteLifetimes), but it skips a module
  // whose floor is already Canonical. The on-demand path commits the floor, so
  // clear the flags here for every function the request chain did not clean.
  if (onDemand) {
    for (auto &F : *silMod) {
      F.setNeedBreakInfiniteLoops(false);
      F.setNeedCompleteLifetimes(false);
    }
  }

  // SILGen can type-check code after the primary files were type-checked,
  // e.g., function bodies with -experimental-lazy-typecheck.
  if (auto *loader = ctx.getClangModuleLoader())
    loader->diagnoseUnusableForeignTypes();

  return silMod;
}

std::unique_ptr<SILModule>
swift::performASTLowering(ModuleDecl *mod, Lowering::TypeConverter &tc,
                          const SILOptions &options,
                          const IRGenOptions *irgenOptions) {
  auto desc = ASTLoweringDescriptor::forWholeModule(mod, tc, options,
                                                    std::nullopt, irgenOptions);
  return evaluateOrFatal(mod->getASTContext().evaluator,
                         ASTLoweringRequest{desc});
}

std::unique_ptr<SILModule> swift::performASTLowering(CompilerInstance &CI,
                                                     SymbolSources Sources) {
  auto *M = CI.getMainModule();
  const auto &Invocation = CI.getInvocation();
  const auto &SILOpts = Invocation.getSILOptions();
  const auto &IRGenOpts = Invocation.getIRGenOptions();
  auto &TC = CI.getSILTypes();
  auto Desc = ASTLoweringDescriptor::forWholeModule(
      M, TC, SILOpts, std::move(Sources), &IRGenOpts);
  return evaluateOrFatal(M->getASTContext().evaluator,
                         ASTLoweringRequest{Desc});
}

std::unique_ptr<SILModule>
swift::performASTLowering(FileUnit &sf, Lowering::TypeConverter &tc,
                          const SILOptions &options,
                          const IRGenOptions *irgenOptions) {
  auto desc =
      ASTLoweringDescriptor::forFile(sf, tc, options, std::nullopt, irgenOptions);
  return evaluateOrFatal(sf.getASTContext().evaluator,
                         ASTLoweringRequest{desc});
}
