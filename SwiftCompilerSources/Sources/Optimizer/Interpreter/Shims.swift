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
/// run. The table stays small on purpose: a shim is a claim about behaviour
/// the interpreter cannot check.
enum Shims {
  typealias Shim = (inout Engine, [InterpValue]) throws -> InterpValue

  static func lookup(_ function: Function) -> Shim? {
    table[function.name.string]
  }

  /// int32_t putchar(int32_t c): the program's output.
  private static let putchar: Shim = { engine, args in
    guard args.count == 1, let c = args[0].unwrappedInt else {
      throw engine.limitation("putchar called with \(args)")
    }
    engine.write(byte: UInt8(truncatingIfNeeded: c.bits))
    // Returns its argument, as C's putchar does on success.
    return args[0]
  }

  private static let table: [String: Shim] = [
    // A C function imported from a module (`import Darwin`) is referenced by
    // the mangled name of its foreign entry point; one declared with
    // @_silgen_name by its plain name.
    "$sSo7putcharys5Int32VACFTo": putchar,
    "putchar": putchar,

    // _assertionFailure(_ prefix: StaticString, _ message: StaticString,
    //                   file: StaticString, line: UInt, flags: UInt32) -> Never
    // The runtime prints "<file>:<line>: <prefix>: <message>" and traps; the
    // interpreter traps with "<prefix>: <message>" at the call.
    "$ss17_assertionFailure__4file4line5flagss5NeverOs12StaticStringV_A2HSus6UInt32VtF": { engine, args in
      let prefix = try staticString(args[0], engine)
      let message = try staticString(args[1], engine)
      throw engine.programTrap(message.isEmpty ? prefix : "\(prefix): \(message)")
    },
  ]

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
