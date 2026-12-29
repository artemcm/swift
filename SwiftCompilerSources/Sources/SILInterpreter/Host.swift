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

  /// The answer of an OS version query (the stdlib's
  /// `_stdlib_is*OSVersionAtLeast*`, or the builtins they call) for a
  /// process that runs as the `-target` platform at its deployment target,
  /// the oldest OS the program can run on. `versions` holds one version
  /// (major, minor, patch), or two for `osVersionOrVariantVersion`; a
  /// "variant" version is the macCatalyst (iOS) one, as the compiler passes
  /// it. `unversioned` for a target OS without versioning.
  func isAvailable(_ query: OSVersionQuery, versions: [Int]) -> OSVersionAnswer

  /// Whether compiled code checks `access` for exclusivity at run time: its
  /// enforcement as IRGen gives it, which is not dynamic for a type known
  /// to be empty, or with -enforce-exclusivity=unchecked.
  func checksAtRunTime(_ access: BeginAccessInst) -> Bool

  /// Whether `builtin "once"` of a token whose initializer is running traps
  /// natively: `swift_once` is `dispatch_once` on Darwin, which traps.
  /// Elsewhere it does not: it aborts on 64-bit Linux (`ulock_lock` finds
  /// the lock is the thread's own), deadlocks on 32-bit Linux (one global
  /// mutex), waits forever on Windows and with the C11 and pthreads
  /// fallbacks, and skips the initializer and runs on in WASI and
  /// Emscripten, which have no threads (`lib/Threading`).
  var onceTrapsOnReentry: Bool { get }

  /// The runtime tag of case `caseIndex` (in declaration order) of the
  /// concrete enum type `type`, as IRGen numbers the cases for `getEnumTag`;
  /// nil if not known.
  func enumTag(ofCase caseIndex: Int, in type: SIL.`Type`) -> Int?

  /// The deinit of the struct or enum `nominal`, from the module's
  /// `sil_moveonlydeinit` tables (deserialized if needed), which compiled
  /// code calls where it destroys a value of the type; nil if the module has
  /// none. Its body may still need loading (`loadBody`).
  func deinitFunction(of nominal: NominalTypeDecl) -> Function?

  /// Writes `bytes` of the program's output, unchanged, where its output
  /// goes. The engine passes them on as the program writes them. Returns why
  /// they could not be written, or nil.
  func write(output bytes: [UInt8]) -> String?
}

/// A question about a type's layout.
public enum LayoutQuery {
  case size, stride, alignment
}

/// The kinds of OS version query: the compiler's OSVersionQueryKind, in its
/// order, which a call to the standard library makes, then the builtin's.
public enum OSVersionQuery: Int {
  case osVersion = 0
  case variantVersion = 1
  case osVersionOrVariantVersion = 2
  /// `builtin "targetOSVersionAtLeast"`, whose version is the `-target`
  /// platform's, as IRGen checks it: the macCatalyst one for a macCatalyst
  /// target, where `osVersion` is never the macCatalyst one.
  case targetVersion = 3

  /// The number of version arguments: major, minor and patch, once or for
  /// both the OS and its variant.
  var argumentCount: Int { self == .osVersionOrVariantVersion ? 6 : 3 }
}

/// The host's answer to an OS version query.
public enum OSVersionAnswer {
  /// Whether the deployment target is at least the query's version. True
  /// holds wherever the program runs; false only at the deployment target,
  /// since a newer OS that the program runs on can answer true.
  case atLeast(Bool)
  /// The target's OS has no versioning (neither an Apple OS nor Android):
  /// the query is false wherever the program runs.
  case unversioned
  /// The query does not apply to the target.
  case notApplicable
  /// A part of a version is too large for the target's runtime to compare
  /// packed, its major in 16 bits and its minor and patch in 8, as
  /// compiler-rt's `__isPlatformVersionAtLeast` does on an Apple OS where
  /// the OS answers, though it compares them whole where it reads the OS's
  /// version from a file: such a query has no one answer.
  case truncated
}
