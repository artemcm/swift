//===--- Floats.swift - Floating point in the SIL interpreter -------------===//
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

/// A `Builtin.FPIEEE32` or `Builtin.FPIEEE64` value, kept as its bit pattern.
/// The decoder stops at builtins on other widths (`Decoder.unmodeledType`).
///
/// Arithmetic uses the host's IEEE 754 operations in the default rounding
/// mode (round to nearest, ties to even), which is what compiled code does
/// for the LLVM instructions of the same names. NaN payloads are whatever the
/// host produces; a program that inspects them may differ from compiled code.
struct FloatValue: Equatable, CustomStringConvertible {
  let bits: UInt64
  /// 32 or 64.
  let width: Int

  init(bits: UInt64, width: Int) {
    self.bits = width == 32 ? bits & 0xFFFF_FFFF : bits
    self.width = width
  }

  init(_ value: Double, width: Int) {
    if width == 32 {
      self.init(bits: UInt64(Float(value).bitPattern), width: 32)
    } else {
      self.init(bits: value.bitPattern, width: 64)
    }
  }

  /// The value as a Double. A 32-bit value converts exactly.
  var double: Double {
    width == 32 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))) : Double(bitPattern: bits)
  }

  var description: String { "\(double) : FPIEEE\(width)" }
}

enum FloatBuiltinOp {
  enum Binary { case add, sub, mul, div, rem }
  enum Compare {
    case oeq, ogt, oge, olt, ole, one, ord
    case ueq, ugt, uge, ult, ule, une, uno
  }
  enum Rounding { case round, rint, trunc, ceil, floor }

  case binary(Binary)
  case negate
  /// `int_fabs`: clears the sign bit.
  case absoluteValue
  /// `int_sqrt`: correctly rounded, as IEEE 754 requires.
  case squareRoot
  case compare(Compare)
  case rounding(Rounding)
  /// `sitofp` and `uitofp`, to a float of `width` bits.
  case fromInteger(signed: Bool, width: Int)
  /// `fptosi` and `fptoui`, to an integer of `width` bits.
  case toInteger(signed: Bool, width: Int)
  /// `fpext` and `fptrunc`.
  case resize(width: Int)
  /// `bitcast` from a float to an integer of `width` bits.
  case bitsToInteger(width: Int)
  /// `bitcast` from an integer to a float of `width` bits.
  case bitsToFloat(width: Int)

  /// The number of operands the builtin takes.
  var operandCount: Int {
    switch self {
    case .binary, .compare: return 2
    case .negate, .absoluteValue, .squareRoot, .rounding, .fromInteger, .toInteger, .resize,
         .bitsToInteger, .bitsToFloat:
      return 1
    }
  }
}

enum Floats {
  /// An operand the interpreter cannot use, such as a pointer word or an
  /// opaque value: a limitation of the interpreter, not a result of the
  /// program. (A `BuiltinError` is a result LLVM leaves undefined.)
  struct OperandError: StopReason {
    let message: String
    var kind: StopKind { .limitation }
    var category: StopCategory { .run }
  }

  /// The builtin `op` of the values in `slots` at `arguments`, read by
  /// index, without an array of them.
  static func evaluate(_ op: FloatBuiltinOp, _ slots: [InterpValue], _ arguments: [Slot]) throws -> InterpValue {
    func float(_ i: Int) throws -> FloatValue {
      guard case .float(let f) = slots[arguments[i]] else {
        throw OperandError(message: "floating-point builtin applied to \(slots[arguments[i]])")
      }
      return f
    }
    func integer(_ i: Int) throws -> IntValue {
      guard case .int(let n) = slots[arguments[i]] else {
        throw OperandError(message: "integer operand expected, found \(slots[arguments[i]])")
      }
      return n
    }

    switch op {
    case .binary(let b):
      let (x, y) = (try float(0), try float(1))
      let (a, c) = (x.double, y.double)
      let r: Double
      switch b {
      case .add: r = a + c
      case .sub: r = a - c
      case .mul: r = a * c
      case .div: r = a / c
      case .rem: r = a.truncatingRemainder(dividingBy: c)
      }
      // For 32-bit operands, the Double result rounds once more to Float;
      // for +, -, *, / and remainder that gives the correctly rounded Float
      // result, because Double has more than twice Float's precision.
      return .float(FloatValue(r, width: x.width))
    case .negate:
      let x = try float(0)
      return .float(FloatValue(bits: x.bits ^ (x.width == 32 ? 0x8000_0000 : 0x8000_0000_0000_0000), width: x.width))
    case .absoluteValue:
      let x = try float(0)
      return .float(FloatValue(bits: x.bits & (x.width == 32 ? 0x7FFF_FFFF : 0x7FFF_FFFF_FFFF_FFFF), width: x.width))
    case .squareRoot:
      let x = try float(0)
      if x.width == 32 {
        let f = Float(bitPattern: UInt32(truncatingIfNeeded: x.bits)).squareRoot()
        return .float(FloatValue(bits: UInt64(f.bitPattern), width: 32))
      }
      return .float(FloatValue(x.double.squareRoot(), width: 64))
    case .compare(let c):
      return .int(IntValue(compare(c, try float(0).double, try float(1).double)))
    case .rounding(let r):
      let x = try float(0)
      let rule: FloatingPointRoundingRule
      switch r {
      case .round: rule = .toNearestOrAwayFromZero
      case .rint: rule = .toNearestOrEven
      case .trunc: rule = .towardZero
      case .ceil: rule = .up
      case .floor: rule = .down
      }
      return .float(FloatValue(x.double.rounded(rule), width: x.width))
    case .fromInteger(let signed, let width):
      let n = try integer(0)
      if width == 32 {
        let f = signed ? Float(n.signed) : Float(n.unsigned)
        return .float(FloatValue(bits: UInt64(f.bitPattern), width: 32))
      }
      return .float(FloatValue(signed ? Double(n.signed) : Double(n.unsigned), width: 64))
    case .toInteger(let signed, let width):
      // The message shows the operand's value as a Double prints it (a
      // Float's is widened first, so a Float 200.7 shows as
      // 200.6999969482422); the range check is of its value rounded toward
      // zero, which is what the conversion keeps.
      let operand = try float(0).double
      let d = operand.rounded(.towardZero)
      if signed {
        let limit = width == 64 ? 9.223372036854775808e18 : Double(Int64(1) << Int64(width - 1))
        guard d >= -limit && d < limit else {
          throw BuiltinError(message: "fptosi of \(operand), which does not fit in Int\(width): the result is undefined")
        }
        return .int(IntValue(signed: Int64(d), width: width))
      }
      let limit = width == 64 ? 1.8446744073709551616e19 : Double(UInt64(1) << UInt64(width))
      guard d >= 0 && d < limit else {
        throw BuiltinError(message: "fptoui of \(operand), which does not fit in UInt\(width): the result is undefined")
      }
      return .int(IntValue(bits: UInt64(d), width: width))
    case .resize(let width):
      return .float(FloatValue(try float(0).double, width: width))
    case .bitsToInteger(let width):
      return .int(IntValue(bits: try float(0).bits, width: width))
    case .bitsToFloat(let width):
      return .float(FloatValue(bits: try integer(0).bits, width: width))
    }
  }

  private static func compare(_ c: FloatBuiltinOp.Compare, _ a: Double, _ b: Double) -> Bool {
    let unordered = a.isNaN || b.isNaN
    switch c {
    case .oeq: return !unordered && a == b
    case .ogt: return !unordered && a > b
    case .oge: return !unordered && a >= b
    case .olt: return !unordered && a < b
    case .ole: return !unordered && a <= b
    case .one: return !unordered && a != b
    case .ord: return !unordered
    case .ueq: return unordered || a == b
    case .ugt: return unordered || a > b
    case .uge: return unordered || a >= b
    case .ult: return unordered || a < b
    case .ule: return unordered || a <= b
    case .une: return unordered || a != b
    case .uno: return unordered
    }
  }
}
