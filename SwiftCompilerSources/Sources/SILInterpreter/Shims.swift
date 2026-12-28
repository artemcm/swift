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

import AST
import SIL

/// Functions without a SIL body that the interpreter implements, keyed by
/// SIL name. Everything else without a body is deserialized or stops the
/// run. The list stays small on purpose: a shim is a claim about behaviour
/// the interpreter cannot check.
enum Shim {
  /// int32_t putchar(int32_t c): the program's output. Its result, the
  /// byte written, takes the type the declaration gives it.
  case putchar(PutcharResult)
  /// swift_willThrowTypedImpl(value, type, conformance): the runtime's hook
  /// for a typed throw, which reports it to a debugger or an installed error
  /// hook. Neither exists in the interpreter, so it does nothing.
  case willThrowTyped
  /// The availability checks `if #available` calls (`@_semantics(
  /// "availability.osversion")`): `_stdlib_isOSVersionAtLeast` (major,
  /// minor, patch), `_stdlib_isVariantOSVersionAtLeast`, and
  /// `_stdlib_isOSVersionAtLeastOrVariantVersionAtLeast` (both versions),
  /// whose bodies are not serialized; and `_stdlib_isOSVersionAtLeast_AEIC`,
  /// which code for iOS calls for each check (`_stdlib_isOSVersionAtLeast`
  /// is transparent there), and whose body in the SDK's library asks the
  /// OS, where this build's answers true for 9999 first. (The decoder runs
  /// no body of such a function.)
  /// The interpreter answers for a process that runs as the `-target`
  /// platform at its deployment target, the oldest OS the program can run
  /// on, so the answer does not depend on the machine running the compiler
  /// (`InterpreterHost.isAvailable`). The mandatory pipeline already folds
  /// checks the deployment target passes. A check above it, which a native
  /// run answers for the OS it runs on, stops where the program's own code
  /// makes it, and answers false where a library function does
  /// (`Engine.osVersionAtLeast`). (A major version of 9999 is above every
  /// deployment target: the standard library's source answers true for it
  /// when built with SWIFT_RUNTIME_OS_VERSIONING, and macOS 27.4's library
  /// answers false.)
  case isOSVersionAtLeast(OSVersionQuery)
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

  /// What `swift_errorInMain` reports before it traps.
  static let errorInMainMessage = "Fatal error: Error raised at top level"
  /// What `swift_unexpectedError` (a failed `try!`) reports before it traps.
  static let unexpectedErrorMessage = "Fatal error: 'try!' expression unexpectedly raised an error"

  init?(_ function: Function) {
    let name = function.name.string
    switch name {
    // A C function imported from a module (`import Darwin`) is referenced by
    // the mangled name of its foreign entry point; one declared with
    // @_silgen_name by its plain name.
    case "$sSo7putcharys5Int32VACFTo", "putchar":
      self = .putchar(PutcharResult(function))
    case "swift_willThrowTypedImpl":
      self = .willThrowTyped
    case "$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF", "$ss31_stdlib_isOSVersionAtLeast_AEICyBi1_Bw_BwBwtF":
      self = .isOSVersionAtLeast(.osVersion)
    case "$ss33_stdlib_isVariantOSVersionAtLeastyBi1_Bw_BwBwtF":
      self = .isOSVersionAtLeast(.variantVersion)
    case "$ss042_stdlib_isOSVersionAtLeastOrVariantVersiondE0yBi1_Bw_BwBwBwBwBwtF":
      self = .isOSVersionAtLeast(.osVersionOrVariantVersion)
    case "$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF":
      self = .assertionFailure
    case "swift_unexpectedError", "swift_unexpectedErrorTyped":
      self = .fatalError(Shim.unexpectedErrorMessage)
    case let typed where typed == "swift_errorInMain" || typed.hasPrefix("$ss17_errorInMainTyped"):
      self = .fatalError(Shim.errorInMainMessage)
    default:
      return nil
    }
  }

  /// Answers a call with `args` made in `caller`.
  func call<Host>(_ engine: inout Engine<Host>, _ args: [InterpValue], from caller: Function) throws -> InterpValue {
    switch self {
    case .putchar(let declared):
      guard args.count == 1, let c = args[0].unwrappedInt else {
        throw engine.limitation("putchar called with \(args)")
      }
      if case .other(let type) = declared {
        throw engine.limitation("putchar declared to return \(type), which C's int result does not give")
      }
      let byte = UInt8(truncatingIfNeeded: c.bits)
      try engine.write(byte: byte)
      // C's putchar returns the byte it wrote, as an unsigned char.
      guard case .integer(let width, let inStruct) = declared else {
        return .aggregate([])
      }
      let result = InterpValue.int(IntValue(bits: UInt64(byte), width: width))
      return inStruct ? .aggregate([result]) : result
    case .willThrowTyped:
      return .aggregate([])
    case .isOSVersionAtLeast(let query):
      return .int(IntValue(try engine.osVersionAtLeast(query, args, madeIn: caller)))
    case .assertionFailure:
      guard args.count == 5 else {
        let n = args.count
        throw engine.limitation("_assertionFailure called with \(n) argument\(n == 1 ? "" : "s"), which takes 5")
      }
      let prefix = try Shim.staticString(args[0], engine)
      let message = try Shim.staticString(args[1], engine)
      // stop-coverage: the program's own message, from its StaticStrings; l0_programs.swift checks one
      throw engine.programTrap(message.isEmpty ? prefix : "\(prefix): \(message)")
    case .fatalError(let message):
      // stop-coverage: passes on a fatalError shim's message; each is listed at its own site in init
      throw engine.programTrap(message)
    }
  }

  /// The text of a `StaticString` whose storage is a pointer: the struct
  /// `(_startPtrOrData: Builtin.Word, _utf8CodeUnitCount: Builtin.Word,
  /// _flags: Builtin.Int8)`, with the pointer word made by `ptrtoint_Word`
  /// from a string literal.
  private static func staticString<Host>(_ value: InterpValue, _ engine: Engine<Host>) throws -> String {
    guard case .aggregate(let fields) = value, fields.count == 3,
          case .pointerWord(let pointer) = fields[0],
          let count = fields[1].unwrappedInt else {
      throw engine.limitation("StaticString that is not a literal: \(value)")
    }
    // The count is the program's; check it before using it as an index.
    guard case .bytes(let bytes) = try Memory.read(pointer.address),
          count.unsigned <= UInt64(bytes.count), pointer.byteOffset >= 0,
          pointer.byteOffset <= bytes.count - Int(count.unsigned) else {
      throw engine.limitation("StaticString storage is not a string literal")
    }
    let text = bytes[pointer.byteOffset ..< pointer.byteOffset + Int(count.unsigned)]
    return String(decoding: text, as: UTF8.self)
  }
}

/// How a `putchar` declaration takes C's `int` result, the byte written. One
/// made with @_silgen_name can give the result any type. A native call reads
/// the low bits of the `int`, so an integer of 8 to 32 bits holds the byte as
/// it does there: bare (`Builtin.Int32`) or as a struct of one (`Int32`,
/// `UInt8`). The result can also be dropped (`()`). Any other type, one wider
/// than the `int` or not an integer, stops the call.
enum PutcharResult {
  case nothing
  case integer(width: Int, inStruct: Bool)
  case other(SIL.`Type`)

  init(_ function: Function) {
    let type = function.resultType
    if type.isVoid {
      self = .nothing
      return
    }
    var integer = type
    var inStruct = false
    if type.isStruct, let fields = type.getNominalFields(in: function), fields.count == 1 {
      integer = fields[0]
      inStruct = true
    }
    let ast = integer.canonicalType
    guard ast.isBuiltinInteger, (8...32).contains(ast.builtinIntegerWidth) else {
      self = .other(type)
      return
    }
    self = .integer(width: ast.builtinIntegerWidth, inStruct: inStruct)
  }
}
