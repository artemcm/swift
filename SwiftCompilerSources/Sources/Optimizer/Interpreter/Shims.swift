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
/// SIL name. Everything else without a body traps. The table stays small on
/// purpose: a shim is a claim about behaviour the interpreter cannot check.
enum Shims {
  typealias Shim = (inout Engine, [InterpValue]) throws -> InterpValue

  static func lookup(_ function: Function) -> Shim? {
    table[function.name.string]
  }

  private static let table: [String: Shim] = [
    // int32_t putchar(int32_t c): the program's output.
    "putchar": { engine, args in
      guard args.count == 1, let c = args[0].unwrappedInt else {
        throw engine.trap("putchar called with \(args)")
      }
      engine.write(byte: UInt8(truncatingIfNeeded: c.bits))
      // Returns its argument, as C's putchar does on success.
      return args[0]
    },
  ]
}
