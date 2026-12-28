//===--- OptimizerBridging.h - header for the OptimizerBridging module ----===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2025 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

#ifndef SWIFT_SILOPTIMIZER_OPTIMIZERBRIDGING_H
#define SWIFT_SILOPTIMIZER_OPTIMIZERBRIDGING_H

/// `OptimizerBridging.h` is imported into Swift. Be *very* careful with what
/// you include here and keep these includes minimal!
///
/// See include guidelines and caveats in `BasicBridging.h`.
#include "swift/AST/ASTBridging.h"
#include "swift/SIL/SILBridging.h"
#include "swift/SILOptimizer/Analysis/ArrayCallKind.h"

#ifndef NOT_COMPILED_WITH_SWIFT_PURE_BRIDGING_MODE

// Pure bridging mode does not permit including any C++/llvm/swift headers.
// See also the comments for `BRIDGING_MODE` in the top-level CMakeLists.txt file.
#ifdef SWIFT_SIL_SILVALUE_H
#error "should not include swift headers into bridging header"
#endif
#ifdef LLVM_SUPPORT_COMPILER_H
#error "should not include llvm headers into bridging header"
#endif

#endif // #ifndef NOT_COMPILED_WITH_SWIFT_PURE_BRIDGING_MODE

SWIFT_BEGIN_NULLABILITY_ANNOTATIONS

namespace swift {
class AliasAnalysis;
class ArraySemanticsCall;
class BasicCalleeAnalysis;
class CalleeList;
class DeadEndBlocks;
class DominanceInfo;
class PostDominanceInfo;
class SILLoopInfo;
class SILLoop;
class SwiftPassInvocation;
class SILVTable;
}

struct BridgedPassContext;

struct BridgedAliasAnalysis {
  swift::AliasAnalysis * _Nonnull aa;

  // Workaround for a compiler bug.
  // When this unused function is removed, the compiler gives an error.
  BRIDGED_INLINE bool unused(BridgedValue address1, BridgedValue address2) const;

  typedef void (* _Nonnull InitFn)(BridgedAliasAnalysis aliasAnalysis, SwiftInt size);
  typedef void (* _Nonnull DestroyFn)(BridgedAliasAnalysis aliasAnalysis);
  typedef BridgedMemoryBehavior (* _Nonnull GetMemEffectFn)(
        BridgedContext context, BridgedAliasAnalysis aliasAnalysis,
        BridgedValue, BridgedInstruction);
  typedef bool (* _Nonnull Escaping2InstFn)(
        BridgedContext context, BridgedAliasAnalysis aliasAnalysis, BridgedValue, BridgedInstruction);
  typedef bool (* _Nonnull Escaping2ValIntFn)(
        BridgedContext context, BridgedAliasAnalysis aliasAnalysis, BridgedValue, BridgedValue);
  typedef bool (* _Nonnull MayAliasFn)(
        BridgedContext context, BridgedAliasAnalysis aliasAnalysis, BridgedValue, BridgedValue);

  static void registerAnalysis(InitFn initFn,
                               DestroyFn destroyFn,
                               GetMemEffectFn getMemEffectsFn,
                               Escaping2InstFn isObjReleasedFn,
                               Escaping2ValIntFn isAddrVisibleFromObjFn,
                               MayAliasFn mayAliasFn);
};

struct BridgedCalleeAnalysis {
  swift::BasicCalleeAnalysis * _Nonnull ca;

  struct CalleeList {
    uint64_t storage[3];

    BRIDGED_INLINE CalleeList(swift::CalleeList list);
    BRIDGED_INLINE swift::CalleeList unbridged() const;

    BRIDGED_INLINE bool isIncomplete() const;
    BRIDGED_INLINE SwiftInt getCount() const;
    SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedFunction getCallee(SwiftInt index) const;
  };

  SWIFT_IMPORT_UNSAFE CalleeList getCallees(BridgedValue callee) const;
  SWIFT_IMPORT_UNSAFE CalleeList getDestructors(BridgedType type, bool isExactType) const;

  typedef bool (* _Nonnull IsDeinitBarrierFn)(BridgedInstruction, BridgedCalleeAnalysis bca);
  typedef BridgedMemoryBehavior (* _Nonnull GetMemBehvaiorFn)(
        BridgedInstruction apply, bool observeRetains, BridgedCalleeAnalysis bca);

  static void registerAnalysis(IsDeinitBarrierFn isDeinitBarrierFn,
                               GetMemBehvaiorFn getEffectsFn);
};

struct BridgedDeadEndBlocksAnalysis {
  swift::DeadEndBlocks * _Nonnull deb;

  BRIDGED_INLINE bool isDeadEnd(BridgedBasicBlock block) const;
};

struct BridgedDomTree;

class BridgedDomChildrenIterator {
  void *_Nullable node;

public:
  BRIDGED_INLINE BridgedDomChildrenIterator(BridgedDomTree tree,
                                            BridgedBasicBlock bb);

  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedBasicBlock next();
};

struct BridgedDomTree {
  swift::DominanceInfo * _Nonnull di;

  BRIDGED_INLINE bool dominates(BridgedBasicBlock dominating, BridgedBasicBlock dominated) const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedBasicBlock getImmediateDominator(BridgedBasicBlock block) const;
};

struct BridgedPostDomTree {
  swift::PostDominanceInfo * _Nonnull pdi;

  BRIDGED_INLINE bool postDominates(BridgedBasicBlock dominating, BridgedBasicBlock dominated) const;
};

struct BridgedOptimizerUtilities {
  typedef void (* _Nonnull UpdateFunctionFn)(BridgedContext, BridgedFunction);
  typedef bool (* _Nonnull ChangeFunctionFn)(BridgedContext, BridgedFunction);
  typedef void (* _Nonnull UpdateLifetimeFunctionFn)(BridgedContext, BridgedFunction, bool);
  typedef void (* _Nonnull UpdateLifetimeValuesFn)(BridgedContext, BridgedArrayRef, BridgedArrayRef);
  typedef BridgedInstruction (* _Nonnull UpdateInstructionFn)(BridgedContext, BridgedInstruction);

  static void registerLifetimeCompletion(UpdateLifetimeFunctionFn completeAllLifetimesFn,
                                         UpdateLifetimeValuesFn completeLifetimeFn);
  static void registerControlFlowUtils(UpdateFunctionFn breakInfiniteLoopsFn);
  static void registerDebugReconstructionSimplification(
      UpdateFunctionFn simplifyDebugReconstructionBlocksFn,
      UpdateInstructionFn simplifyDebugReconstructionBlockFn);
  static void registerBorrowAccessorFixup(ChangeFunctionFn fixupBorrowAccessorsFn);
};

struct BridgedLoopTree {
  swift::SILLoopInfo * _Nonnull li;
  
  BRIDGED_INLINE SwiftInt getTopLevelLoopCount() const;
  BRIDGED_INLINE BridgedLoop getLoop(SwiftInt index) const;
  BRIDGED_INLINE bool isInLoop(BridgedBasicBlock block) const;
  BRIDGED_INLINE BridgedLoop getInnermostLoop(BridgedBasicBlock block) const;
  
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedBasicBlock splitEdge(BridgedBasicBlock bb, SwiftInt edgeIndex, BridgedDomTree domTree) const;
};

struct BridgedPassContext {
  swift::SwiftPassInvocation * _Nonnull invocation;

  BridgedPassContext(swift::SwiftPassInvocation * _Nonnull invocation) : invocation(invocation) {}
  BRIDGED_INLINE BridgedPassContext(BridgedContext ctxt);

  BRIDGED_INLINE bool hadError() const;
  BRIDGED_INLINE void notifyDependencyOnBodyOf(BridgedFunction otherFunction) const;

  BRIDGED_INLINE void updateAnalysis() const;

  // Analysis

  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedAliasAnalysis getAliasAnalysis() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedCalleeAnalysis getCalleeAnalysis() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedDeadEndBlocksAnalysis getDeadEndBlocksAnalysis() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedDomTree getDomTree() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedPostDomTree getPostDomTree() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedDeclObj getSwiftArrayDecl() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedDeclObj getSwiftMutableSpanDecl() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedLoopTree getLoopTree() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedLoop getLoop() const;
  
  // Array semantics call
  
  static BRIDGED_INLINE ArrayCallKind getArraySemanticsCallKind(BridgedInstruction inst);
  BRIDGED_INLINE bool canHoistArraySemanticsCall(BridgedInstruction inst, BridgedInstruction toInst) const;
  BRIDGED_INLINE void hoistArraySemanticsCall(BridgedInstruction inst, BridgedInstruction beforeInst) const;

  // Closures

  static SWIFT_IMPORT_UNSAFE OptionalBridgedInstruction
  getNonEscapingClosureConversion(BridgedInstruction partialApply);

  // AST

  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE
  BridgedDiagnosticEngine getDiagnosticEngine() const;
  BRIDGED_INLINE bool isWholeModule() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedDeclObj getModuleDecl() const;

  // SIL modifications

  struct DevirtResult {
    OptionalBridgedInstruction newApply;
    bool cfgChanged;
  };

  bool tryOptimizeApplyOfPartialApply(BridgedInstruction closure) const;
  bool tryDeleteDeadClosure(BridgedInstruction closure, bool needKeepArgsAlive) const;

  /// Visits the type of every non-copyable nominal type declared in this
  /// module for which IRGen may emit type metadata (and therefore value
  /// witnesses, which destroy the type).
  /// Also every exported type specialization.
  void visitTypesWithEmittedMetadata(
      void *_Nonnull context,
      void (*_Nonnull callback)(void *_Nonnull context, BridgedType type)) const;

  /// Visits the conformance of every non-generic witness table in this module
  /// which IRGen emits eagerly in Embedded Swift, i.e. the ones of
  /// `@export(interface)` conformances.
  /// Also the conformances of exported type specializations.
  void visitConformancesWithEagerlyEmittedWitnessTables(
      void *_Nonnull context,
      void (*_Nonnull callback)(void *_Nonnull context,
                                BridgedConformance conformance)) const;

  SWIFT_IMPORT_UNSAFE DevirtResult tryDevirtualizeApply(BridgedInstruction apply, bool isMandatory) const;
  bool tryOptimizeKeypath(BridgedInstruction apply) const;
  SWIFT_IMPORT_UNSAFE OptionalBridgedValue constantFoldBuiltin(BridgedInstruction builtin) const;
  SWIFT_IMPORT_UNSAFE OptionalBridgedValue simplifyInstruction(BridgedInstruction inst) const;
  SWIFT_IMPORT_UNSAFE OptionalBridgedFunction specializeFunction(BridgedFunction function,
                                                                 BridgedSubstitutionMap substitutions,
                                                                 bool convertIndirectToDirect,
                                                                 bool isMandatory) const;
  void deserializeAllCallees(BridgedFunction function, bool deserializeAll) const;
  bool specializeClassMethodInst(BridgedInstruction cm) const;
  bool specializeWitnessMethodInst(BridgedInstruction wm) const;
  bool specializeKeyPathInst(BridgedInstruction kpi) const;
  bool specializeAppliesInFunction(BridgedFunction function, bool isMandatory) const;
  bool unrollPackLoopsInFunction(BridgedFunction function) const;
  BridgedOwnedString mangleOutlinedVariable(BridgedFunction function) const;
  BridgedOwnedString mangleAsyncRemoved(BridgedFunction function) const;

  struct ClosureArgMangling {
    SwiftInt argIdx;
    OptionalBridgedInstruction inst;
    SwiftInt otherArgIdx;
  };

  struct DifferentiableFunctionArgMangling {
    SwiftInt argIdx;
    BridgedInstruction inst;
    BridgedInstruction originalRoot;
    BridgedInstruction jvpRoot;
    BridgedInstruction vjpRoot;
  };

  BridgedOwnedString mangleWithDeadArgs(BridgedArrayRef bridgedDeadArgIndices, BridgedFunction function) const;

  struct SignatureSpecializedArgMangling {
    SwiftInt argIdx;

    enum class Kind {
      ownedToGuaranteed, guaranteedToOwned, dead, explode
    } kind;
  };

  BridgedOwnedString mangleWithSignatureSpecializedArgs(BridgedArrayRef bridgedArgSpecializations,
                                                        bool resultOwnedToGuaranteed,
                                                        BridgedFunction function) const;
  BridgedOwnedString mangleWithClosureArgs(BridgedArrayRef closureArgManglings, BridgedFunction applySiteCallee) const;
  BridgedOwnedString mangleWithConstCaptureArgs(BridgedArrayRef bridgedConstArgs,
                                                BridgedFunction applySiteCallee) const;
  BridgedOwnedString mangleWithBoxToStackPromotedArgs(BridgedArrayRef bridgedPromotedArgIndices,
                                                      BridgedFunction bridgedOriginalFunction) const;
  BridgedOwnedString mangleWithExplodedPackArgs(BridgedArrayRef bridgedPackArgs,
                                                BridgedFunction applySiteCallee) const;
  BridgedOwnedString mangleWithDifferentiableFunctionArgs(
      BridgedArrayRef bridgedDifferentiableFunctionArgs,
      BridgedFunction applySiteCallee) const;
  BridgedOwnedString mangleWithChangedRepresentation(BridgedFunction applySiteCallee) const;

  bool inlineFunction(BridgedInstruction apply, bool mandatoryInline) const;
  void eraseFunction(BridgedFunction function) const;

  BRIDGED_INLINE bool shouldExpand(BridgedType type) const;

  // IRGen

  SwiftInt getStaticSize(BridgedType type) const;
  /// The answer of an OS version query of kind \p queryKind
  /// (OSVersionQueryKind, or 3 for `builtin "targetOSVersionAtLeast"`,
  /// whose version is the `-target` platform's) on \p versions (3 or 6
  /// components, as passed to the query function) for a process that runs
  /// as the `-target` platform at its deployment target: 1 or 0, or -1 if
  /// the query does not apply, or -2 on an Apple OS if a part is too large
  /// for compiler-rt's packed comparison. Versions are normalized as AvailabilityQuery
  /// normalizes them, so a "variant" version is the macCatalyst one. On
  /// Android only the major counts, as compiler-rt compares it there. For a
  /// target whose OS has no versioning (neither an Apple OS nor Android),
  /// -3: the query is false wherever the program runs, as the standard
  /// library answers there.
  SwiftInt isOSVersionQueryTrue(SwiftInt queryKind,
                                BridgedArrayRef versions) const;
  /// What getEnumTag returns for case \p caseIndex (in declaration order)
  /// of the enum type \p enumType: IRGen's tag index, which numbers cases
  /// with a payload first, where a case whose payload is empty and trivial,
  /// or which is unavailable, counts as one without a payload. -1 if not
  /// known: no IRGen module, not an enum, a C-compatible enum, for which
  /// compiled code has no consistent answer, or a resilient enum, whose
  /// tags are its own module's.
  SwiftInt getEnumTagIndex(BridgedType enumType, SwiftInt caseIndex) const;
  /// Whether compiled code checks the begin_access \p access for
  /// exclusivity at run time: IRGen's effective enforcement of it is
  /// dynamic. Without an IRGen module, its own enforcement is dynamic and
  /// dynamic enforcement is on.
  bool checksAccessAtRunTime(BridgedInstruction access) const;
  /// Whether the target's OS is an Apple OS.
  bool targetOSIsDarwin() const;
  /// The exit status a POSIX shell reports for a program killed by a Swift
  /// trap on the target: 128 plus SIGILL where llvm.trap is an undefined
  /// instruction (x86 `ud2`, 32-bit ARM `udf`, RISC-V `unimp`, SystemZ),
  /// plus SIGTRAP where it is a breakpoint (AArch64 `brk`, and others). (A
  /// Windows process ends with an exception code instead.)
  SwiftInt getNativeTrapExitStatus() const;
  /// Writes \p bytes to stdout unchanged and flushes it. Returns why that
  /// failed, or an empty string. A write to a pipe without a reader fails
  /// rather than raising SIGPIPE.
  BridgedOwnedString writeToStdout(BridgedStringRef bytes) const;
  /// Writes \p bytes to a new file at \p path, made by exclusive create, so
  /// it fails if anything is there, a file or a symbolic link: a file that
  /// came to the path while the program ran is not replaced. If the write
  /// fails, the file it made goes. Returns why it failed, or an empty
  /// string. It writes outside the virtual file system
  /// and the output backend, so only for an action that is neither sandboxed
  /// nor cached, as -interpret-sil is (it is how the interpreter writes its
  /// stop record, whose path the run checked before it began).
  BridgedOwnedString writeNewFile(BridgedStringRef path,
                                  BridgedStringRef bytes) const;
  /// `text` as a JSON string, quoted and escaped as llvm::json writes it.
  static BridgedOwnedString jsonQuoted(BridgedStringRef text);
  SWIFT_IMPORT_UNSAFE BridgedSubstitutionMap
  getWitnessMethodSubstitutions(BridgedInstruction applySite, BridgedFunction witness,
                                BridgedConformance conformance,
                                BridgedSubstitutionMap origSubs) const;
  SwiftInt getStaticAlignment(BridgedType type) const;
  SwiftInt getStaticStride(BridgedType type) const;
  bool canMakeStaticObjectReadOnly(BridgedType type) const;
  bool hasClassFixedMetadataLayout(BridgedDeclObj classDecl) const;
  bool fitsInOpaqueExistentialPayload(BridgedType type) const;

  // Stack nesting and other notifications

  BRIDGED_INLINE void notifyInvalidatedStackNesting() const;
  BRIDGED_INLINE bool getNeedFixStackNesting() const;
  void fixStackNesting(BridgedFunction function) const;

  BRIDGED_INLINE bool getNeedBreakInfiniteLoops() const;
  BRIDGED_INLINE void setNeedBreakInfiniteLoops(bool value) const;
  BRIDGED_INLINE bool getNeedCompleteLifetimes() const;
  BRIDGED_INLINE void setNeedCompleteLifetimes(bool value) const;

  // Access SIL module data structures

  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedFunction getFirstFunctionInModule() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE static OptionalBridgedFunction getNextFunctionInModule(BridgedFunction function);
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedGlobalVar getFirstGlobalInModule() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE static OptionalBridgedGlobalVar getNextGlobalInModule(BridgedGlobalVar global);
  BRIDGED_INLINE SwiftInt getNumVTables() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedVTable getVTable(SwiftInt index) const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedWitnessTable getFirstWitnessTableInModule() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE static OptionalBridgedWitnessTable getNextWitnessTableInModule(
                                                                                  BridgedWitnessTable table);
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE OptionalBridgedDefaultWitnessTable getFirstDefaultWitnessTableInModule() const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE static OptionalBridgedDefaultWitnessTable getNextDefaultWitnessTableInModule(
                                                                                  BridgedDefaultWitnessTable table);

  // Passmanager housekeeping

  BRIDGED_INLINE bool continueWithNextSubpassRun(OptionalBridgedInstruction inst) const;
  BRIDGED_INLINE bool continueWithNextSubpassRun(OptionalBridgedValue value) const;
  SWIFT_IMPORT_UNSAFE BRIDGED_INLINE BridgedContext initializeNestedPassContext(BridgedFunction newFunction) const;
  BRIDGED_INLINE void deinitializedNestedPassContext() const;
  BRIDGED_INLINE void
  addFunctionToPassManagerWorklist(BridgedFunction newFunction,
                                   BridgedFunction oldFunction) const;

  // Options

  enum class AssertConfiguration {
    Debug = 0,
    Release = 1,
    Unchecked = 2
  };

  BRIDGED_INLINE bool useAggressiveReg2MemForCodeSize() const;
  BRIDGED_INLINE bool enableStackProtection() const;
  BRIDGED_INLINE bool enableMergeableTraps() const;
  BRIDGED_INLINE bool interpretSIL() const;
  BRIDGED_INLINE SwiftInt getInterpreterTraceLevel() const;
  BRIDGED_INLINE SwiftInt getInterpreterTraceFunctionCount() const;
  BRIDGED_INLINE BridgedStringRef getInterpreterTraceFunction(SwiftInt index) const;
  BRIDGED_INLINE SwiftInt getInterpreterRecentEvents() const;
  BRIDGED_INLINE BridgedStringRef getInterpreterStopJSONPath() const;
  BRIDGED_INLINE SwiftInt getInterpreterMaxSteps() const;
  BRIDGED_INLINE void setInterpretedProgramExitStatus(SwiftInt status,
                                                      bool trapped) const;
  /// The SIL name of the program's entry point
  /// (ASTContext::getEntryPointFunctionName).
  BridgedOwnedString getEntryPointFunctionName() const;
  BRIDGED_INLINE bool hasFeature(BridgedFeature feature) const;
  BRIDGED_INLINE bool shouldRemoveCondFail(BridgedStringRef message, BridgedStringRef function) const;
  BRIDGED_INLINE bool enableMoveInoutStackProtection() const;
  BRIDGED_INLINE AssertConfiguration getAssertConfiguration() const;
  bool enableSimplificationFor(BridgedInstruction inst) const;
  bool enableMandatoryVerification(BridgedFunction function) const;
  BRIDGED_INLINE bool enableWMORequiredDiagnostics() const;
  BRIDGED_INLINE bool noAllocations() const;

  // Temporary for AddressableParameters Bootstrapping.

  // Closure specializer
  SWIFT_IMPORT_UNSAFE BridgedFunction createSpecializedFunctionDeclaration(BridgedStringRef specializedName,
                                                        const BridgedParameterInfo * _Nullable specializedBridgedParams,
                                                        SwiftInt paramCount,
                                                        const BridgedResultInfo *_Nullable specializedBridgedResults,
                                                        SwiftInt resultCount,
                                                        BridgedFunction bridgedOriginal,
                                                        BridgedASTType::FunctionTypeRepresentation representation,
                                                        bool makeBare,
                                                        bool preserveGenericSignature) const;

  bool completeLifetime(BridgedValue value) const;
};

bool BeginApply_canInline(BridgedInstruction beginApply);

struct BridgedInferredVariableName {
  /// Empty if no name could be inferred.
  BridgedStringRef name;
  OptionalBridgedValue root;
};

/// See `VariableNameInferrer::inferNameAndRoot()`.
BridgedInferredVariableName
VariableNameInferrer_inferNameAndRoot(BridgedValue value);

enum class BridgedDynamicCastResult {
  willSucceed,
  maySucceed,
  willFail
};

BridgedDynamicCastResult classifyDynamicCastBridged(BridgedCanType sourceTy, BridgedCanType destTy,
                                                    BridgedFunction function,
                                                    bool sourceTypeIsExact);

BridgedDynamicCastResult classifyDynamicCastBridged(BridgedInstruction inst);

//===----------------------------------------------------------------------===//
//                          Pass registration
//===----------------------------------------------------------------------===//

struct BridgedFunctionPassCtxt {
  BridgedFunction function;
  BridgedContext passContext;
} ;

struct BridgedInstructionPassCtxt {
  BridgedInstruction instruction;
  BridgedContext passContext;
};

typedef void (* _Nonnull BridgedModulePassRunFn)(BridgedContext);
typedef void (* _Nonnull BridgedFunctionPassRunFn)(BridgedFunctionPassCtxt);
typedef void (* _Nonnull BridgedInstructionPassRunFn)(BridgedInstructionPassCtxt);

void SILPassManager_registerModulePass(BridgedStringRef name,
                                       BridgedModulePassRunFn runFn);
void SILPassManager_registerFunctionPass(BridgedStringRef name,
                                         BridgedFunctionPassRunFn runFn);
void SILCombine_registerInstructionPass(BridgedStringRef instClassName,
                                        BridgedInstructionPassRunFn runFn);

void registerFunctionTestThunk(SwiftNativeFunctionTestThunk);
void registerFunctionTest(BridgedStringRef, void *_Nonnull nativeSwiftContext);

#ifndef PURE_BRIDGING_MODE
// In _not_ PURE_BRIDGING_MODE, briding functions are inlined and therefore inluded in the header file.
#include "OptimizerBridgingImpl.h"
#else
// For fflush and stdout
#include <stdio.h>
#endif

SWIFT_END_NULLABILITY_ANNOTATIONS

#endif
