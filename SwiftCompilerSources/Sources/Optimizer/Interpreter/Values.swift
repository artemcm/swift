//===--- Values.swift - Values of the SIL interpreter ---------------------===//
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

/// A builtin integer of 1 to 64 bits, stored zero-extended in `bits`.
///
/// Width 0 marks a `Builtin.IntLiteral` whose value fits in 64 signed bits.
struct IntValue: Equatable, CustomStringConvertible {
  let bits: UInt64
  let width: Int

  init(bits: UInt64, width: Int) {
    self.width = width
    self.bits = width == 0 || width >= 64 ? bits : bits & ((1 << UInt64(width)) - 1)
  }

  init(signed value: Int64, width: Int) {
    self.init(bits: UInt64(bitPattern: value), width: width)
  }

  init(_ flag: Bool) {
    self.init(bits: flag ? 1 : 0, width: 1)
  }

  /// The value read as a two's complement integer of `width` bits.
  var signed: Int64 {
    if width == 0 || width >= 64 { return Int64(bitPattern: bits) }
    let shift = UInt64(64 - width)
    return Int64(bitPattern: bits << shift) >> Int64(shift)
  }

  var unsigned: UInt64 { bits }

  var isTrue: Bool { bits != 0 }

  /// The literal width 0 reads as 64 bits for arithmetic.
  var effectiveWidth: Int { width == 0 ? 64 : width }

  var description: String { "\(signed) : Int\(width == 0 ? "Literal" : String(width))" }
}

/// A value held in an interpreter slot.
///
/// T1 knows integers, structs and tuples (both are `aggregate`, with fields in
/// declaration order), and functions. Memory comes with T3.
indirect enum InterpValue: CustomStringConvertible {
  case int(IntValue)
  case aggregate([InterpValue])
  case function(Function)
  /// A value the interpreter cannot look into, such as `main`'s `argv`.
  /// Any use other than passing it on traps.
  case opaque(String)
  case uninitialized

  var description: String {
    switch self {
    case .int(let i): return i.description
    case .aggregate(let fields): return "(" + fields.map { $0.description }.joined(separator: ", ") + ")"
    case .function(let f): return "@\(f.name)"
    case .opaque(let what): return "<\(what)>"
    case .uninitialized: return "<uninitialized>"
    }
  }

  /// The integer inside this value: the value itself, or the single field of a
  /// struct wrapper such as `Int32`.
  var unwrappedInt: IntValue? {
    switch self {
    case .int(let i): return i
    case .aggregate(let fields) where fields.count == 1: return fields[0].unwrappedInt
    default: return nil
    }
  }
}
