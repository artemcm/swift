//===--- Shims.swift - Functions the SIL interpreter answers itself -------===//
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

import SIL

/// Functions without a SIL body that the interpreter implements, keyed by
/// SIL name. Everything else without a body is deserialized or stops the
/// run. The list stays small on purpose: a shim is a claim about behaviour
/// the interpreter cannot check.
enum Shim {
  /// int32_t putchar(int32_t c): the program's output.
  case putchar
  /// swift_willThrowTypedImpl(value, type, conformance): the runtime's hook
  /// for a typed throw, which reports it to a debugger or an installed error
  /// hook. Neither exists in the interpreter, so it does nothing.
  case willThrowTyped
  /// The availability checks `if #available` calls (`@_semantics(
  /// "availability.osversion")`), whose bodies are not serialized:
  /// `_stdlib_isOSVersionAtLeast` (major, minor, patch),
  /// `_stdlib_isVariantOSVersionAtLeast`, and
  /// `_stdlib_isOSVersionAtLeastOrVariantVersionAtLeast` (both versions).
  /// The interpreter answers for the deployment target, the oldest OS the
  /// program can run on, so the answer does not depend on the machine running
  /// the compiler. The mandatory pipeline already folds checks the deployment
  /// target passes; a check left in the SIL answers false here, where a
  /// native run on a newer OS can answer true. (The standard library's source
  /// answers true for a major version of 9999 when it is built with
  /// SWIFT_RUNTIME_OS_VERSIONING, but the OS's library that a native program
  /// calls need not: macOS 27.4's answers false, as the interpreter does.)
  case isOSVersionAtLeast(variant: Bool)
  case isOSVersionAtLeastOrVariant
  /// _assertionFailure(_ prefix: StaticString, _ message: StaticString,
  ///                   file: StaticString, line: UInt, flags: UInt32) -> Never.
  /// The runtime prints "<file>:<line>: <prefix>: <message>" and traps; the
  /// interpreter traps with "<prefix>: <message>" at the call.
  case assertionFailure
  /// Functions that report an error and trap, whose messages need the
  /// error's description, which the interpreter cannot print yet:
  /// `swift_unexpectedError` and `swift_unexpectedErrorTyped` (a failed
  /// `try!`), `swift_errorInMain` and `_errorInMainTyped` (an error thrown
  /// out of top-level code). The typed ones are emitted into the client, so
  /// shims are consulted before bodies.
  case fatalError(String)

  init?(_ function: Function) {
    let name = function.name.string
    switch name {
    // A C function imported from a module (`import Darwin`) is referenced by
    // the mangled name of its foreign entry point; one declared with
    // @_silgen_name by its plain name.
    case "$sSo7putcharys5Int32VACFTo", "putchar":
      self = .putchar
    case "swift_willThrowTypedImpl":
      self = .willThrowTyped
    case "$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF":
      self = .isOSVersionAtLeast(variant: false)
    case "$ss33_stdlib_isVariantOSVersionAtLeastyBi1_Bw_BwBwtF":
      self = .isOSVersionAtLeast(variant: true)
    case "$ss042_stdlib_isOSVersionAtLeastOrVariantVersiondE0yBi1_Bw_BwBwBwBwBwtF":
      self = .isOSVersionAtLeastOrVariant
    case "$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF":
      self = .assertionFailure
    case "swift_unexpectedError", "swift_unexpectedErrorTyped":
      self = .fatalError("Fatal error: 'try!' expression unexpectedly raised an error")
    case "swift_errorInMain":
      self = .fatalError("Fatal error: Error raised at top level")
    default:
      if name.hasPrefix("$ss17_errorInMainTyped") {
        self = .fatalError("Fatal error: Error raised at top level")
        return
      }
      return nil
    }
  }

  func call(_ engine: inout Engine, _ args: [InterpValue]) throws -> InterpValue {
    switch self {
    case .putchar:
      guard args.count == 1, let c = args[0].unwrappedInt else {
        throw engine.limitation("putchar called with \(args)")
      }
      let byte = UInt8(truncatingIfNeeded: c.bits)
      engine.write(byte: byte)
      // C's putchar returns the byte it wrote, as an unsigned char, in the
      // shape of its argument (`Int32`, or a bare `Builtin.Int32` in SIL).
      let result = InterpValue.int(IntValue(bits: UInt64(byte), width: c.width))
      if case .aggregate = args[0] {
        return .aggregate([result])
      }
      return result
    case .willThrowTyped:
      return .aggregate([])
    case .isOSVersionAtLeast(let variant):
      let version = try Shim.version(args, from: 0, engine)
      return .int(IntValue(Shim.isAvailable(version, variant: variant, engine)))
    case .isOSVersionAtLeastOrVariant:
      let version = try Shim.version(args, from: 0, engine)
      let variantVersion = try Shim.version(args, from: 3, engine)
      return .int(IntValue(Shim.isAvailable(version, variant: false, engine)
                           || Shim.isAvailable(variantVersion, variant: true, engine)))
    case .assertionFailure:
      let prefix = try Shim.staticString(args[0], engine)
      let message = try Shim.staticString(args[1], engine)
      throw engine.programTrap(message.isEmpty ? prefix : "\(prefix): \(message)")
    case .fatalError(let message):
      throw engine.programTrap(message)
    }
  }

  private static func version(_ args: [InterpValue], from start: Int, _ engine: Engine) throws -> (Int, Int, Int) {
    guard args.count >= start + 3, let major = args[start].unwrappedInt, let minor = args[start + 1].unwrappedInt,
          let patch = args[start + 2].unwrappedInt else {
      throw engine.limitation("OS version check called with \(args)")
    }
    return (Int(major.signed), Int(minor.signed), Int(patch.signed))
  }

  private static func isAvailable(_ version: (Int, Int, Int), variant: Bool, _ engine: Engine) -> Bool {
    engine.isDeploymentTarget(atLeast: version, variant: variant) ?? false
  }

  /// The text of a `StaticString` whose storage is a pointer: the struct
  /// `(_startPtrOrData: Builtin.Word, _utf8CodeUnitCount: Builtin.Word,
  /// _flags: Builtin.Int8)`, with the pointer word made by `ptrtoint_Word`
  /// from a string literal.
  private static func staticString(_ value: InterpValue, _ engine: Engine) throws -> String {
    guard case .aggregate(let fields) = value, fields.count == 3,
          case .pointerWord(let pointer) = fields[0],
          let count = fields[1].unwrappedInt else {
      throw engine.limitation("StaticString that is not a literal: \(value)")
    }
    guard case .bytes(let bytes) = try Memory.read(pointer.address),
          pointer.byteOffset + Int(count.unsigned) <= bytes.count else {
      throw engine.limitation("StaticString storage is not a string literal")
    }
    let text = bytes[pointer.byteOffset ..< pointer.byteOffset + Int(count.unsigned)]
    return String(decoding: text, as: UTF8.self)
  }
}
