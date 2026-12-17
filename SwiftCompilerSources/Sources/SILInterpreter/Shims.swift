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
  /// _stdlib_isOSVersionAtLeast(major, minor, patch) -> Builtin.Int1.
  /// Answered for the deployment target, the oldest OS the program can run
  /// on, so the answer does not depend on the machine running the compiler.
  /// The mandatory pipeline already folds checks the deployment target
  /// passes; a check left in the SIL answers false here, where a native run
  /// on a newer OS can answer true.
  case isOSVersionAtLeast
  /// _assertionFailure(_ prefix: StaticString, _ message: StaticString,
  ///                   file: StaticString, line: UInt, flags: UInt32) -> Never.
  /// The runtime prints "<file>:<line>: <prefix>: <message>" and traps; the
  /// interpreter traps with "<prefix>: <message>" at the call.
  case assertionFailure

  init?(_ function: Function) {
    switch function.name.string {
    // A C function imported from a module (`import Darwin`) is referenced by
    // the mangled name of its foreign entry point; one declared with
    // @_silgen_name by its plain name.
    case "$sSo7putcharys5Int32VACFTo", "putchar":
      self = .putchar
    case "swift_willThrowTypedImpl":
      self = .willThrowTyped
    case "$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF":
      self = .isOSVersionAtLeast
    case "$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF":
      self = .assertionFailure
    default:
      return nil
    }
  }

  func call(_ engine: inout Engine, _ args: [InterpValue]) throws -> InterpValue {
    switch self {
    case .putchar:
      guard args.count == 1, let c = args[0].unwrappedInt else {
        throw engine.limitation("putchar called with \(args)")
      }
      engine.write(byte: UInt8(truncatingIfNeeded: c.bits))
      // Returns its argument, as C's putchar does on success.
      return args[0]
    case .willThrowTyped:
      return .aggregate([])
    case .isOSVersionAtLeast:
      guard args.count == 3, let major = args[0].unwrappedInt, let minor = args[1].unwrappedInt,
            let patch = args[2].unwrappedInt else {
        throw engine.limitation("_stdlib_isOSVersionAtLeast called with \(args)")
      }
      let target = engine.deploymentTarget
      let asked = (Int(major.signed), Int(minor.signed), Int(patch.signed))
      return .int(IntValue(target >= asked))
    case .assertionFailure:
      let prefix = try Shim.staticString(args[0], engine)
      let message = try Shim.staticString(args[1], engine)
      throw engine.programTrap(message.isEmpty ? prefix : "\(prefix): \(message)")
    }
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
