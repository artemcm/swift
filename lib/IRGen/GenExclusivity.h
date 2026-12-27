//===--- GenExclusivity.h - Exclusivity enforcement in IRGen ----*- C++ -*-===//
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

#ifndef SWIFT_IRGEN_GENEXCLUSIVITY_H
#define SWIFT_IRGEN_GENEXCLUSIVITY_H

#include "swift/SIL/SILInstruction.h"

namespace swift {
namespace irgen {
class IRGenModule;

/// The enforcement IRGen gives \p access: its own, except that a dynamic
/// access is not checked at run time for a type known to be empty, or when
/// dynamic exclusivity enforcement is off (-enforce-exclusivity=unchecked).
SILAccessEnforcement getEffectiveEnforcement(IRGenModule &IGM,
                                             BeginAccessInst *access);

} // end namespace irgen
} // end namespace swift

#endif
