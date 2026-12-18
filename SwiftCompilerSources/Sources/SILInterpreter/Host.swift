//===--- Host.swift - What the SIL interpreter needs from the compiler ----===//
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

public import AST
public import SIL

/// The compiler services the interpreter uses, and the only way it reaches
/// the compiler beyond reading SIL. Whoever runs the interpreter (today the
/// `sil-interpreter` module pass) implements it. Nothing in this module
/// depends on passes or pass contexts.
public protocol InterpreterHost {
  /// Makes `function`'s body available, deserializing it from its module if
  /// needed. Returns false if it has no body to give.
  func loadBody(of function: Function) -> Bool

  /// The witness table of a root conformance, deserialized if needed.
  func loadWitnessTable(for conformance: Conformance) -> WitnessTable?

  /// The substitutions for calling `witness` for `conformance` from
  /// `applySite`, where the apply site's own substitutions are replaced by
  /// `original` (already substituted with the caller's generic arguments).
  func witnessSubstitutions(applySite: Instruction, witness: Function, conformance: Conformance,
                            original: SubstitutionMap) -> SubstitutionMap

  /// The size, stride, or alignment in bytes of a type lowered maximally
  /// abstracted, as IRGen lays it out for the `sizeof` builtins; nil if it is
  /// not known statically.
  func layout(_ query: LayoutQuery, of type: SIL.`Type`) -> Int?

  /// Whether the deployment target (or, for `variant`, the target variant)
  /// is at least `version` (major, minor, patch); nil if there is no target
  /// variant. False for a target OS without versioning. The interpreter
  /// answers availability for the oldest OS the program can run on.
  func isDeploymentTarget(atLeast version: (Int, Int, Int), variant: Bool) -> Bool?

  /// The runtime tag of case `caseIndex` (in declaration order) of the
  /// concrete enum type `type`, as IRGen numbers the cases for `getEnumTag`;
  /// nil if not known.
  func enumTag(ofCase caseIndex: Int, in type: SIL.`Type`) -> Int?
}

/// A question about a type's layout.
public enum LayoutQuery {
  case size, stride, alignment
}
