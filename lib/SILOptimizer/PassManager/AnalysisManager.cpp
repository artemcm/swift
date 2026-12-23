//===--- AnalysisManager.cpp - Owner of the SIL analyses ------------------===//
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

#include "swift/SILOptimizer/PassManager/AnalysisManager.h"
#include "../../IRGen/IRGenModule.h"
#include "swift/SIL/Notifications.h"
#include "swift/SIL/SILModule.h"
#include "swift/SILOptimizer/Analysis/PassManagerVerifierAnalysis.h"

using namespace swift;

namespace {

/// Tells an analysis manager's analyses about deserialized functions.
class AnalysisManagerDeserializationNotificationHandler final
    : public DeserializationNotificationHandler {
  SILAnalysisManager *AM;

public:
  explicit AnalysisManagerDeserializationNotificationHandler(
      SILAnalysisManager *AM)
      : AM(AM) {}

  StringRef getName() const override {
    return "AnalysisManagerDeserializationNotificationHandler";
  }

  /// Observe that we deserialized a function declaration.
  void didDeserialize(ModuleDecl *mod, SILFunction *fn) override {
    AM->notifyAnalysisOfFunction(fn);
  }
};

} // end anonymous namespace

SILAnalysisManager::SILAnalysisManager(SILModule *M, SILPassManager *owner,
                                       irgen::IRGenModule *IRMod)
    : Mod(M), owner(owner), IRMod(IRMod) {
#define SIL_ANALYSIS(NAME)                                                     \
  Analyses[(size_t)SILAnalysis::Kind::NAME] = create##NAME##Analysis(Mod);
#include "swift/SILOptimizer/Analysis/Analysis.def"

  for (SILAnalysis *A : Analyses)
    A->initialize(*this);

  std::unique_ptr<DeserializationNotificationHandler> handler(
      new AnalysisManagerDeserializationNotificationHandler(this));
  deserializationNotificationHandler = handler.get();
  M->registerDeserializationNotificationHandler(std::move(handler));
}

SILAnalysisManager::~SILAnalysisManager() {
  // Before we do anything further, verify our analyses. This is a natural
  // point at which to verify.
  //
  // TODO: We currently do not verify the module here since the verifier asserts
  // in the normal build. This should be enabled and those problems resolved
  // either by changing the verifier or treating those asserts as signs of a
  // bug.
  for (auto *A : Analyses) {
    if (skipsVerifierAnalysisCheck &&
        A == getAnalysis<PassManagerVerifierAnalysis>())
      continue;
    // verifyFull, not verify, so that an analysis can run a more expensive
    // check once, when its pass manager is destroyed. The default verifyFull
    // does nothing; PassManagerVerifierAnalysis overrides it.
    A->verifyFull();
  }

  // Remove our deserialization notification handler.
  Mod->removeDeserializationNotificationHandler(
      deserializationNotificationHandler);

  // delete the analysis.
  for (auto *A : Analyses) {
    assert(!A->isLocked() &&
           "Deleting a locked analysis. Did we forget to unlock ?");
    delete A;
  }

  if (irgen) {
    // getIRGenModule created both, so this analysis manager owns them.
    delete IRMod;
    delete irgen;
  }
}

irgen::IRGenModule *SILAnalysisManager::getIRGenModule() {
  // We need an IRGenModule to get the actual sizes from type lowering.
  // Creating an IRGenModule involves some effort, let's cache it for the
  // whole pass.
  if (IRMod == nullptr) {
    auto *irgenOpts = Mod->getIRGenOptionsOrNull();
    if (!irgenOpts)
      return nullptr;

    if (irgen == nullptr)
      irgen = new irgen::IRGenerator(*irgenOpts, *Mod);
    auto targetMachine = irgen->createTargetMachine();
    assert(targetMachine && "failed to create target");
    IRMod = new irgen::IRGenModule(*irgen, std::move(targetMachine));
  }

  return IRMod;
}

void SILAnalysisManager::verifyAnalyses() const {
  if (Mod->getOptions().VerifyNone)
    return;

  for (auto *A : Analyses) {
    A->verify();
  }
}

void SILAnalysisManager::verifyAnalyses(SILFunction *F) const {
  if (Mod->getOptions().VerifyNone)
    return;

  for (auto *A : Analyses) {
    A->verify(F);
  }
}
