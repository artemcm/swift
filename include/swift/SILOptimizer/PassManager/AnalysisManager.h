//===--- AnalysisManager.h - Owner of the SIL analyses ----------*- C++ -*-===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//
///
/// SILAnalysisManager holds the analyses of Analysis.def, the deserialization
/// notification handler that tells them about deserialized functions, and the
/// IRGen objects that layout queries create. SILPassManager holds the state of
/// its pipeline run and forwards analysis access and invalidation to its
/// analysis manager.
///
/// Each pass manager creates and owns one analysis manager, which also keeps
/// state of that owner: the owner itself, the pass manager that is running a
/// pass, and whether the owner's run skips PassManagerVerifierAnalysis's
/// check.
///
//===----------------------------------------------------------------------===//

#ifndef SWIFT_SILOPTIMIZER_PASSMANAGER_ANALYSISMANAGER_H
#define SWIFT_SILOPTIMIZER_PASSMANAGER_ANALYSISMANAGER_H

#include "swift/SILOptimizer/Analysis/Analysis.h"
#include "llvm/ADT/STLExtras.h"
#include "llvm/Support/SaveAndRestore.h"
#include <array>

namespace swift {

class DeserializationNotificationHandler;
class SILFunction;
class SILModule;
class SILPassManager;

namespace irgen {
class IRGenModule;
class IRGenerator;
} // namespace irgen

/// The analyses of a module and the notifications that keep them current.
class SILAnalysisManager {
  /// The module that the analyses describe.
  SILModule *Mod;

  /// The pass manager that created this analysis manager and owns it.
  SILPassManager *owner;

  /// An optional IRGenModule: given at construction, or created by
  /// getIRGenModule.
  irgen::IRGenModule *IRMod;

  /// Non-null if getIRGenModule created IRMod. Then this analysis manager owns
  /// both.
  irgen::IRGenerator *irgen = nullptr;

  /// All registered analyses, indexed by their SILAnalysis::Kind.
  std::array<SILAnalysis *, (size_t)SILAnalysis::Kind::numKinds> Analyses;

  /// The handler that tells the analyses about deserialized functions.
  ///
  /// The SILModule owns it and outlives this analysis manager. The pointer
  /// lets the destructor remove the handler.
  DeserializationNotificationHandler *deserializationNotificationHandler =
      nullptr;

  /// The innermost pass manager that is running a pass, or null.
  SILPassManager *runningPassManager = nullptr;

  /// Set by skipVerifierAnalysisCheck.
  bool skipsVerifierAnalysisCheck = false;

public:
  /// Creates and initializes the analyses of Analysis.def, and registers a
  /// deserialization notification handler with \p M.
  SILAnalysisManager(SILModule *M, SILPassManager *owner,
                     irgen::IRGenModule *IRMod);

  /// Verifies the analyses (SILAnalysis::verifyFull), removes the
  /// deserialization notification handler, and deletes the analyses and the
  /// IRGen objects that getIRGenModule created.
  ~SILAnalysisManager();

  SILAnalysisManager(const SILAnalysisManager &) = delete;
  SILAnalysisManager &operator=(const SILAnalysisManager &) = delete;

  /// Returns the registered analysis of type T.
  template <typename T>
  T *getAnalysis() {
    return static_cast<T *>(Analyses[(size_t)swift::getAnalysisKind<T>()]);
  }

  /// Returns the function analysis info of type T for function \p f.
  template <typename T>
  T *getAnalysis(SILFunction *f) {
    SILAnalysis *A = Analyses[(size_t)swift::getAnalysisKind<T>()];
    return static_cast<FunctionAnalysisBase<T> *>(A)->get(f);
  }

  /// Returns the IRGenModule given at construction, or else one created and
  /// cached on first use. Returns null if the module has no IRGen options.
  irgen::IRGenModule *getIRGenModule();

  /// Invalidates all analyses that are not locked.
  void invalidateAllAnalysis() {
    for (auto *A : Analyses)
      if (!A->isLocked())
        A->invalidate();
  }

  /// Invalidates \p K of function \p F in all analyses that are not locked.
  void invalidateAnalysis(SILFunction *F, SILAnalysis::InvalidationKind K) {
    for (auto *A : Analyses)
      if (!A->isLocked())
        A->invalidate(F, K);
  }

  /// Tells all analyses that are not locked that witness tables or vtables
  /// changed.
  void invalidateFunctionTables() {
    for (auto *A : Analyses)
      if (!A->isLocked())
        A->invalidateFunctionTables();
  }

  /// Tells all analyses about function \p F, which is new or modified.
  void notifyAnalysisOfFunction(SILFunction *F) {
    for (auto *A : Analyses)
      A->notifyAddedOrModifiedFunction(F);
  }

  /// Tells all analyses that are not locked that \p F will be deleted.
  void notifyWillDeleteFunction(SILFunction *F) {
    for (auto *A : Analyses)
      if (!A->isLocked())
        A->notifyWillDeleteFunction(F);
  }

  /// Verifies all analyses, unless verification is off (`-sil-verify-none`).
  void verifyAnalyses() const;

  /// Verifies all analyses, limited to \p F where an analysis supports it.
  void verifyAnalyses(SILFunction *F) const;

  /// Precomputes all analyses for \p F.
  void forcePrecomputeAnalyses(SILFunction *F) {
    for (auto *A : Analyses)
      A->forcePrecompute(F);
  }

  /// Returns true if no analysis is locked.
  bool analysesUnlocked() const {
    return llvm::none_of(Analyses,
                         [](SILAnalysis *A) { return A->isLocked(); });
  }

  /// Makes the destructor skip PassManagerVerifierAnalysis's module-wide
  /// check, for an owner whose run adds functions that the analysis is not
  /// told about. The owner's SILPassManager::executeScoped calls it, and it
  /// stays in effect until the destructor.
  void skipVerifierAnalysisCheck() { skipsVerifierAnalysisCheck = true; }

  /// Returns the innermost pass manager that is running a pass, or the owner
  /// if none is. An analysis that needs the running pass's state, such as its
  /// pass invocation or closure group, asks for it here at query time instead
  /// of keeping a pass manager.
  ///
  /// Only the owner runs passes with its analysis manager today, so this
  /// always returns the owner. The difference matters once pass managers
  /// share an analysis manager.
  SILPassManager *getRunningPassManager() const {
    return runningPassManager ? runningPassManager : owner;
  }

  /// Makes \p PM the running pass manager until the returned object is
  /// destroyed, which restores the previous one. SILPassManager calls it in
  /// runPassOnFunction, runClosureGroupPass, and runModulePass.
  [[nodiscard]] llvm::SaveAndRestore<SILPassManager *>
  setRunningPassManager(SILPassManager *PM) {
    return {runningPassManager, PM};
  }
};

} // end namespace swift

#endif
