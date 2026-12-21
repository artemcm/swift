//===--- SILGenRequests.cpp - Requests for SIL Generation  ----------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2020 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#include "swift/AST/SILGenRequests.h"
#include "SILGen.h"
#include "SILGenRequestTrace.h"
#include "swift/AST/ASTContext.h"
#include "swift/AST/Attr.h"
#include "swift/AST/AutoDiff.h"
#include "swift/AST/Decl.h"
#include "swift/AST/DiagnosticsSIL.h"
#include "swift/AST/FileUnit.h"
#include "swift/AST/Module.h"
#include "swift/AST/ParameterList.h"
#include "swift/AST/PropertyWrappers.h"
#include "swift/AST/SourceFile.h"
#include "swift/SIL/SILModule.h"
#include "swift/Basic/Assertions.h"
#include "swift/Basic/Defer.h"
#include "swift/SIL/SILDifferentiabilityWitness.h"
#include "swift/SIL/SILFunction.h"
#include "swift/SIL/SILModule.h"
#include "swift/SILOptimizer/PassManager/PassManager.h"
#include "swift/SILOptimizer/PassManager/PassPipeline.h"
#include "swift/Subsystems.h"
#include "llvm/Support/Debug.h"

#define DEBUG_TYPE "silgen-requests"

using namespace swift;
using namespace swift::silgen_trace;

#ifndef NDEBUG
unsigned swift::silgen_trace::requestTraceDepth = 0;
#endif

namespace swift {
// Implement the SILGen type zone (zone 12).
#define SWIFT_TYPEID_ZONE SILGen
#define SWIFT_TYPEID_HEADER "swift/AST/SILGenTypeIDZone.def"
#include "swift/Basic/ImplementTypeIDZone.h"
#undef SWIFT_TYPEID_ZONE
#undef SWIFT_TYPEID_HEADER
} // end namespace swift

void swift::simple_display(llvm::raw_ostream &out,
                           const ASTLoweringDescriptor &desc) {
  auto *MD = dyn_cast<ModuleDecl *>(desc.context);
  auto *unit = dyn_cast<FileUnit *>(desc.context);
  if (MD) {
    out << "Lowering AST to SIL for module " << MD->getName();
  } else {
    assert(unit);
    out << "Lowering AST to SIL for file ";
    simple_display(out, unit);
  }
}

SourceLoc swift::extractNearestSourceLoc(const ASTLoweringDescriptor &desc) {
  return SourceLoc();
}

evaluator::DependencySource ASTLoweringRequest::readDependencySource(
    const evaluator::DependencyRecorder &e) const {
  auto &desc = std::get<0>(getStorage());

  // We don't track dependencies in whole-module mode.
  if (isa<ModuleDecl *>(desc.context)) {
    return nullptr;
  }

  // If we have a single source file, it's the source of dependencies.
  return dyn_cast<SourceFile>(cast<FileUnit *>(desc.context));
}

ArrayRef<FileUnit *> ASTLoweringDescriptor::getFilesToEmit() const {
  // If we have a specific set of SILDeclRefs to emit, we don't emit any whole
  // files.
  if (SourcesToEmit)
    return {};

  if (auto *mod = dyn_cast<ModuleDecl *>(context))
    return mod->getFiles();

  // For a single file, we can form an ArrayRef that points at its storage in
  // the union.
  return llvm::ArrayRef(*context.getAddrOfPtr1());
}

SourceFile *ASTLoweringDescriptor::getSourceFileToParse() const {
#ifndef NDEBUG
  auto sfCount = llvm::count_if(getFilesToEmit(), [](FileUnit *file) {
    return isa<SourceFile>(file);
  });
  auto silFileCount = llvm::count_if(getFilesToEmit(), [](FileUnit *file) {
    auto *SF = dyn_cast<SourceFile>(file);
    return SF && SF->Kind == SourceFileKind::SIL;
  });
  assert(silFileCount == 0 || (silFileCount == 1 && sfCount == 1) &&
         "Cannot currently mix a .sil file with other SourceFiles");
#endif

  for (auto *file : getFilesToEmit()) {
    // Skip other kinds of files.
    auto *SF = dyn_cast<SourceFile>(file);
    if (!SF)
      continue;

    // Given the above precondition that a .sil file isn't mixed with other
    // SourceFiles, we can return a SIL file if we have it, or return nullptr.
    if (SF->Kind == SourceFileKind::SIL) {
      return SF;
    } else {
      return nullptr;
    }
  }
  return nullptr;
}

SILFunction *
SILFunctionInterfaceRequest::evaluate(Evaluator &evaluator,
                                      SILDeclRef constant) const {
  LLVM_DEBUG(traceIndent() << "-> SILFunctionInterfaceRequest: ";
             constant.print(llvm::dbgs()); llvm::dbgs() << "\n");
  TraceScope _ts1;
  auto *SGM = constant.getASTContext().getActiveSILGenModule();
  ASSERT(SGM && "SILFunctionInterfaceRequest evaluated outside SILGen scope");
  return SGM->getFunction(constant, NotForDefinition);
}

SILFunction *
SILFunctionBodyRequest::evaluate(Evaluator &evaluator,
                                 SILDeclRef constant) const {
  LLVM_DEBUG(traceIndent() << "-> SILFunctionBodyRequest: ";
             constant.print(llvm::dbgs()); llvm::dbgs() << "\n");
  TraceScope _ts2;
  auto *SGM = constant.getASTContext().getActiveSILGenModule();
  ASSERT(SGM && "SILFunctionBodyRequest evaluated outside SILGen scope");

  // Get or create the function declaration via the interface request.
  auto *f = evaluateOrFatal(evaluator,
                            SILFunctionInterfaceRequest{constant});

  // If the function already has a body (e.g., deserialized from a
  // cross-module .swiftmodule or already emitted via the non-request
  // path), skip emission. Do NOT upgrade linkage: cross-module
  // functions should retain their external linkage.
  if (!f->empty())
    return f;

  // A body that legacy's gate declines stays a declaration (D15), with the
  // external linkage that the interface request gave it.
  if (!SGM->shouldEmitBodyOnDemand(constant))
    return f;

  // The interface request uses NotForDefinition linkage. Upgrade to
  // definition linkage before emitting the body.
  if (isAvailableExternally(f->getLinkage()))
    f->setLinkage(constant.getLinkage(ForDefinition));

  // Emit the function body.
  if (!f->empty())
    return f;

  // Emit the function body. Callee references discovered during emission
  // are created via SILGenModule::getFunction and may be queued in
  // pendingForcedFunctions. The drain loop in ASTLoweringRequest handles
  // emitting those bodies.
  unsigned errorsBefore = SGM->onDemandErrorCount;
  SGM->emitFunctionDefinition(constant, f);
  if (SGM->onDemandErrorCount != errorsBefore)
    SGM->bodiesWithErrors.insert(f);
  return f;
}

SILFunction *
CleanedSILFunctionRequest::evaluate(Evaluator &evaluator,
                                    SILDeclRef constant) const {
  LLVM_DEBUG(traceIndent() << "-> CleanedSILFunctionRequest: ";
             constant.print(llvm::dbgs()); llvm::dbgs() << "\n");
  TraceScope _ts3;
  auto *f = evaluateOrFatal(evaluator,
                            SILFunctionBodyRequest{constant});
  // A declaration has no body to clean.
  if (f->empty() || f->isAlreadyCanonical())
    return f;

  // Clear pass-notification flags set during SIL construction.
  // SILGenCleanup handles these concerns unconditionally, but the pass
  // manager asserts flags are false before starting.
  f->setNeedBreakInfiniteLoops(false);
  f->setNeedCompleteLifetimes(false);

  auto &silMod = f->getModule();
  if (auto *SGM = silMod.getASTContext().getActiveSILGenModule())
    ASSERT(!SGM->deferCanonicalization &&
           "CleanedSILFunctionRequest evaluated while canonicalization is deferred");
  SILPassManager PM(&silMod, /*isMandatory=*/true, /*IRMod=*/nullptr);
  PM.executePassPipelinePlan(
      SILPassPipelinePlan::getSILGenPassPipeline(silMod.getOptions()),
      f);
  return f;
}

/// A closure or local function: a member of its scope's closure component.
/// On demand, the closure's body may not exist yet, so this reads the
/// declaration, not the body's markers (ClosureGroupSchedule's closure links).
static bool isClosureOrLocalFunction(SILDeclRef ref) {
  if (ref.getAbstractClosureExpr())
    return true;
  return ref.isFunc() && ref.hasDecl() &&
         ref.getDecl()->getDeclContext()->isLocalContext();
}

/// Adds \p ref's function to \p members once its body is cleaned, unless
/// it has no body or is already canonical.
static void addCleanedMember(Evaluator &evaluator, SILDeclRef ref,
                             llvm::SmallSetVector<SILFunction *, 8> &members) {
  auto *f = evaluateOrFatal(evaluator, CleanedSILFunctionRequest{ref});
  if (f->isDefinition() && !f->isAlreadyCanonical())
    members.insert(f);
}

/// The closure component of \p root, as far as it can be found from \p root
/// on demand: \p root, then each closure and local function that a member
/// references, transitively, and each other function that references such a
/// closure, since a closure link joins both ends. A closure can have several
/// scopes: a @backDeployed function's body and its fallback both reference
/// the closures in it. A function's references are counted, so the module is
/// searched for the other scopes only when the members don't account for all
/// of a closure's references. Each member's body is emitted and run through
/// the SILGen pipeline. A closure that another root's run already
/// canonicalized is not a member.
static void collectClosureComponent(Evaluator &evaluator, SILFunction *root,
                                    llvm::SmallSetVector<SILFunction *, 8> &members) {
  members.insert(root);
  llvm::SmallDenseMap<SILFunction *, unsigned, 8> refsFromMembers;
  for (unsigned i = 0; i < members.size(); ++i) {
    SILFunction *member = members[i];
    for (auto &block : *member) {
      for (auto &inst : block) {
        auto *ref = dyn_cast<FunctionRefBaseInst>(&inst);
        if (!ref)
          continue;
        SILFunction *callee = ref->getInitiallyReferencedFunction();
        ++refsFromMembers[callee];
        if (members.count(callee) || callee->isAlreadyCanonical())
          continue;
        SILDeclRef calleeRef = callee->getDeclRef();
        if (!calleeRef || !isClosureOrLocalFunction(calleeRef))
          continue;
        addCleanedMember(evaluator, calleeRef, members);
      }
    }
    if (i + 1 < members.size())
      continue;
    // Every member is scanned. Find the closures referenced from outside.
    llvm::SmallPtrSet<SILFunction *, 4> outsideRefs;
    for (SILFunction *closure : members) {
      SILDeclRef closureRef = closure->getDeclRef();
      if (closureRef && isClosureOrLocalFunction(closureRef) &&
          closure->getRefCount() > refsFromMembers.lookup(closure))
        outsideRefs.insert(closure);
    }
    if (outsideRefs.empty())
      break;
    // Collect first: cleaning a scope can add functions to the module.
    llvm::SmallVector<SILDeclRef, 4> scopes;
    auto *SGM = root->getASTContext().getActiveSILGenModule();
    for (SILFunction &scope : root->getModule()) {
      if (SGM && SGM->functionsInRunningComponents.count(&scope))
        continue;
      if (members.count(&scope) || !scope.isDefinition() ||
          scope.isAlreadyCanonical() || !scope.getDeclRef())
        continue;
      bool references = false;
      for (auto &block : scope) {
        for (auto &inst : block)
          if (auto *ref = dyn_cast<FunctionRefBaseInst>(&inst))
            if (outsideRefs.count(ref->getInitiallyReferencedFunction())) {
              references = true;
              break;
            }
        if (references)
          break;
      }
      if (references)
        scopes.push_back(scope.getDeclRef());
    }
    for (SILDeclRef scope : scopes)
      addCleanedMember(evaluator, scope, members);
    // Stop unless a scope was added; its own references are scanned next.
    if (i + 1 == members.size())
      break;
  }
  // A capture edge from a member to a definition outside the component
  // would make a group pass read or write outside its group; the passes'
  // membership checks report it.
}

/// Runs the function-only diagnostic pipeline once over \p f's closure
/// component, so that the closure group passes see each closure with its
/// scope, then marks the other members canonical, so that their own requests
/// skip the pipelines. The caller marks \p f.
/// Runs the function-only diagnostic pipeline over f's closure component and
/// returns true, or returns false if the component may not be diagnosed: as
/// legacy runs no SIL pass after SILGen reported an error, a component whose
/// bodies diagnosed one is left undiagnosed, and so is every component once
/// seeding diagnosed one (SILGenModule::skipOnDemandDiagnostics).
static bool diagnoseClosureComponent(Evaluator &evaluator, SILFunction *f) {
  auto &silMod = f->getModule();
  auto *SGM = silMod.getASTContext().getActiveSILGenModule();
  if (SGM)
    ASSERT(!SGM->deferCanonicalization &&
           "diagnoseClosureComponent evaluated while canonicalization is deferred");
  llvm::SmallSetVector<SILFunction *, 8> members;
  collectClosureComponent(evaluator, f, members);
  DEBUG_WITH_TYPE("silgen-requests", {
    llvm::dbgs() << "[component] " << f->getName() << ":";
    for (SILFunction *member : members)
      llvm::dbgs() << " " << member->getName();
    llvm::dbgs() << "\n";
  });
  // The bodies that the members' OnDemandSILLinker would otherwise meet
  // missing (D18).
  if (SGM)
    for (SILFunction *member : members)
      SGM->emitOnDemandBodiesReferencedBy(member);
  if (SGM && (SGM->skipOnDemandDiagnostics ||
              llvm::any_of(members, [&](SILFunction *member) {
                return SGM->bodiesWithErrors.count(member);
              }))) {
    DEBUG_WITH_TYPE("silgen-requests",
                    llvm::dbgs() << "[component not diagnosed] "
                                 << f->getName() << "\n");
    SGM->undiagnosedFunctions.insert(members.begin(), members.end());
    return false;
  }
  {
    llvm::SmallVector<SILFunction *, 8> entered;
    if (SGM)
      for (SILFunction *member : members)
        if (SGM->functionsInRunningComponents.insert(member).second)
          entered.push_back(member);
    SWIFT_DEFER {
      for (SILFunction *member : entered)
        SGM->functionsInRunningComponents.erase(member);
    };
    SILPassManager PM(&silMod, /*isMandatory=*/true, /*IRMod=*/nullptr);
    PM.executePassPipelinePlan(
        SILPassPipelinePlan::getFunctionOnlyDiagnosticPassPipeline(
            silMod.getOptions()),
        members.getArrayRef());
  }
  for (SILFunction *member : members)
    if (member != f && member->isDefinition())
      member->setFunctionStage(SILStage::Canonical);
  return true;
}

SILFunction *
DiagnosedSILFunctionRequest::evaluate(Evaluator &evaluator,
                                      SILDeclRef constant) const {
  LLVM_DEBUG(traceIndent() << "-> DiagnosedSILFunctionRequest: ";
             constant.print(llvm::dbgs()); llvm::dbgs() << "\n");
  TraceScope _ts4;
  auto *f = evaluateOrFatal(evaluator,
                            CleanedSILFunctionRequest{constant});
  // A declaration has no body to diagnose.
  if (f->empty() || f->isAlreadyCanonical())
    return f;

  // CanonicalSILFunctionRequest marks f.
  diagnoseClosureComponent(evaluator, f);
  return f;
}

SILFunction *
CanonicalSILFunctionRequest::evaluate(Evaluator &evaluator,
                                      SILDeclRef constant) const {
  LLVM_DEBUG(traceIndent() << "-> CanonicalSILFunctionRequest: ";
             constant.print(llvm::dbgs()); llvm::dbgs() << "\n");
  TraceScope _ts5;
  auto *f = evaluateOrFatal(evaluator,
                            DiagnosedSILFunctionRequest{constant});
  // Only a function with a body reaches the Canonical stage, and only one
  // that was diagnosed.
  auto *SGM = f->getASTContext().getActiveSILGenModule();
  if (!f->empty() && !f->isAlreadyCanonical() &&
      !(SGM && SGM->undiagnosedFunctions.count(f)))
    f->setFunctionStage(SILStage::Canonical);
  return f;
}

void CanonicalSILFunctionRequest::diagnoseCycle(
    DiagnosticEngine &diags) const {
  auto constant = std::get<0>(getStorage());
  if (constant.hasDecl()) {
    if (auto *afd = dyn_cast<AbstractFunctionDecl>(constant.getDecl())) {
      if (afd->isTransparent()) {
        diags.diagnose(afd->getLoc(), diag::circular_transparent);
        return;
      }
    }
    diags.diagnose(constant.getDecl()->getLoc(), diag::circular_inlineAlways);
  }
}

void CanonicalSILFunctionRequest::noteCycleStep(
    DiagnosticEngine &diags) const {
  auto constant = std::get<0>(getStorage());
  if (constant.hasDecl())
    diags.diagnose(constant.getDecl()->getLoc(), diag::note_while_inlining);
}

SILFunction *
CanonicalSynthesizedFunctionRequest::evaluate(Evaluator &evaluator,
                                              SILFunction *f) const {
  LLVM_DEBUG(traceIndent() << "-> CanonicalSynthesizedFunctionRequest: "
                           << f->getName() << "\n");
  TraceScope _ts;

  if (f->isAlreadyCanonical())
    return f;
  if (f->empty())
    return f;

  auto &silMod = f->getModule();
  // As legacy emits them at reference, before any pass can drop one.
  if (auto *SGM = silMod.getASTContext().getActiveSILGenModule()) {
    ASSERT(!SGM->deferCanonicalization &&
           "CanonicalSynthesizedFunctionRequest evaluated while canonicalization is deferred");
    SGM->emitOnDemandBodiesReferencedBy(f);
  }

  // Clear pass-notification flags; the pass manager asserts they're false
  // (as in CleanedSILFunctionRequest::evaluate).
  f->setNeedBreakInfiniteLoops(false);
  f->setNeedCompleteLifetimes(false);

  {
    SILPassManager PM(&silMod, /*isMandatory=*/true, /*IRMod=*/nullptr);
    PM.executePassPipelinePlan(
        SILPassPipelinePlan::getSILGenPassPipeline(silMod.getOptions()), f);
  }
  // A synthesized function can hold user code with closures, such as a
  // global's lazy initializer: its component, as for a declaration's body.
  if (diagnoseClosureComponent(evaluator, f))
    f->setFunctionStage(SILStage::Canonical);
  return f;
}

// MARK: Auxiliary-emission requests

evaluator::SideEffect
AuxiliaryDeclEmissionRequest::evaluate(Evaluator &evaluator,
                                       ValueDecl *decl) const {
  LLVM_DEBUG(traceIndent() << "-> AuxiliaryDeclEmissionRequest: "
                           << decl->getName() << "\n");
  TraceScope _ts;
  auto *SGM = decl->getASTContext().getActiveSILGenModule();
  ASSERT(SGM &&
         "AuxiliaryDeclEmissionRequest evaluated outside SILGen scope");

  // Mirror legacy emitAbstractFuncDecl preconditions.
  ASSERT(ABIRoleInfo(decl).providesAPI() &&
         "AuxiliaryDeclEmissionRequest evaluated on ABI-only decl");

  (void)evaluateOrDefault(evaluator, ArgumentGeneratorsRequest{decl}, {});

  // A subscript or an enum element has only argument generators
  // (SILGenType::visitSubscriptDecl, visitEnumElementDecl).
  auto *afd = dyn_cast<AbstractFunctionDecl>(decl);
  if (!afd)
    return {};

  if (afd->getAttrs().getAttribute<CDeclAttr>())
    (void)evaluateOrDefault(evaluator, CDeclThunkRequest{afd}, {});
  if (afd->getDistributedThunk())
    (void)evaluateOrDefault(evaluator, DistributedThunkRequest{afd}, {});
  if (afd->isBackDeployed())
    (void)evaluateOrDefault(evaluator, BackDeploymentRequest{afd}, {});
  for (auto *derivAttr : afd->getAttrs().getAttributes<DerivativeAttr>()) {
    (void)evaluateOrDefault(
        evaluator,
        SILDifferentiabilityWitnessRequest{afd, derivAttr}, nullptr);
  }
  return {};
}

evaluator::SideEffect
ArgumentGeneratorsRequest::evaluate(Evaluator &evaluator,
                                    ValueDecl *decl) const {
  LLVM_DEBUG(traceIndent() << "-> ArgumentGeneratorsRequest: "
                           << decl->getName() << "\n");
  TraceScope _ts;
  auto *SGM = decl->getASTContext().getActiveSILGenModule();
  ASSERT(SGM);

  // Mirror SILGenModule::emitArgumentGenerators, emitDefaultArgGenerator, and
  // emitPropertyWrapperBackingInitializer, with emitOrDelayFunction's delay
  // heuristic: a function legacy would delay is left for a reference.
  auto emitOrDelay = [&](SILDeclRef ref) {
    if (!SGM->delayFunctionOnDemand(ref))
      SGM->canonicalizeOnDemand(ref);
  };
  auto *params = decl->getParameterList();
  if (!params)
    return {};
  unsigned i = 0;
  for (auto *param : *params) {
    if (param->isDefaultArgument()) {
      auto kind = param->getDefaultArgumentKind();
      if (kind == DefaultArgumentKind::Normal ||
          kind == DefaultArgumentKind::StoredProperty)
        emitOrDelay(SILDeclRef::getDefaultArgGenerator(decl, i));
    }
    if (param->hasExternalPropertyWrapper() &&
        !SGM->M.getOptions().SkipNonExportableDecls) {
      auto initInfo = param->getPropertyWrapperInitializerInfo();
      if (initInfo.hasInitFromWrappedValue())
        emitOrDelay(SILDeclRef(
            param, SILDeclRef::Kind::PropertyWrapperBackingInitializer));
      if (initInfo.hasInitFromProjectedValue())
        emitOrDelay(SILDeclRef(
            param, SILDeclRef::Kind::PropertyWrapperInitFromProjectedValue));
    }
    ++i;
  }
  return {};
}

evaluator::SideEffect
CDeclThunkRequest::evaluate(Evaluator &evaluator,
                            AbstractFunctionDecl *afd) const {
  LLVM_DEBUG(traceIndent() << "-> CDeclThunkRequest: " << afd->getName()
                           << "\n");
  TraceScope _ts;
  auto *cdeclAttr = afd->getAttrs().getAttribute<CDeclAttr>();
  if (!cdeclAttr || !cdeclAttr->Underscored)
    return {};
  auto *SGM = afd->getASTContext().getActiveSILGenModule();
  ASSERT(SGM);
  SGM->canonicalizeOnDemand(SILDeclRef(afd).asForeign());
  return {};
}

evaluator::SideEffect
DistributedThunkRequest::evaluate(Evaluator &evaluator,
                                  AbstractFunctionDecl *afd) const {
  LLVM_DEBUG(traceIndent() << "-> DistributedThunkRequest: "
                           << afd->getName() << "\n");
  TraceScope _ts;
  auto *thunkDecl = afd->getDistributedThunk();
  if (!thunkDecl || !thunkDecl->hasBody() || thunkDecl->isBodySkipped())
    return {};
  auto *SGM = afd->getASTContext().getActiveSILGenModule();
  ASSERT(SGM);
  SGM->canonicalizeOnDemand(SILDeclRef(thunkDecl).getDistributedThunkDeclRef());
  return {};
}

evaluator::SideEffect
BackDeploymentRequest::evaluate(Evaluator &evaluator,
                                AbstractFunctionDecl *afd) const {
  LLVM_DEBUG(traceIndent() << "-> BackDeploymentRequest: "
                           << afd->getName() << "\n");
  TraceScope _ts;
  // Legacy emitAbstractFuncDecl's condition. A destructor's fallback comes
  // from emitMoveOnlyDestructor, and a member without a body of its own has
  // nothing to use as one.
  if (!afd->isBackDeployed() || isa<DestructorDecl>(afd))
    return {};
  if (!afd->hasBody() && !afd->getAttrs().hasAttribute<BackDeployedAttr>() &&
      !(isa<AccessorDecl>(afd) && cast<AccessorDecl>(afd)
                                      ->getStorage()
                                      ->getAttrs()
                                      .hasAttribute<BackDeployedAttr>()))
    return {};
  auto *SGM = afd->getASTContext().getActiveSILGenModule();
  ASSERT(SGM);
  SGM->canonicalizeOnDemand(
      SILDeclRef(afd).asBackDeploymentKind(
          SILDeclRef::BackDeploymentKind::Fallback));
  SGM->canonicalizeOnDemand(
      SILDeclRef(afd).asBackDeploymentKind(
          SILDeclRef::BackDeploymentKind::Thunk));
  return {};
}

SILDifferentiabilityWitness *
SILDifferentiabilityWitnessRequest::evaluate(
    Evaluator &evaluator, AbstractFunctionDecl *afd,
    DerivativeAttr *derivAttr) const {
  LLVM_DEBUG(traceIndent() << "-> SILDifferentiabilityWitnessRequest: "
                           << afd->getName() << "\n");
  TraceScope _ts;
  auto *SGM = afd->getASTContext().getActiveSILGenModule();
  ASSERT(SGM);

  auto *witness = SGM->emitWitnessForDerivativeAttr(afd, derivAttr);
  if (!witness)
    return nullptr;

  // Canonicalize each derivative thunk produced by the witness emission,
  // honoring the seeding barrier (D25).
  auto canonicalize = [&](SILFunction *thunk) {
    if (!thunk)
      return;
    if (auto thunkRef = thunk->getDeclRef()) {
      SGM->canonicalizeOnDemand(thunkRef);
    } else {
      SGM->canonicalizeSynthesizedOnDemand(thunk);
    }
  };
  canonicalize(witness->getJVP());
  canonicalize(witness->getVJP());
  return witness;
}

// Define request evaluation functions for each of the SILGen requests.
static AbstractRequestFunction *silGenRequestFunctions[] = {
#define SWIFT_REQUEST(Zone, Name, Sig, Caching, LocOptions)                    \
  reinterpret_cast<AbstractRequestFunction *>(&Name::evaluateRequest),
#include "swift/AST/SILGenTypeIDZone.def"
#undef SWIFT_REQUEST
};

void swift::registerSILGenRequestFunctions(Evaluator &evaluator) {
  evaluator.registerRequestFunctions(Zone::SILGen,
                                     silGenRequestFunctions);
}
