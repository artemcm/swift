//===--- Builtins.swift - Integer builtins of the SIL interpreter ---------===//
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

/// Undefined behaviour in a builtin. Division by zero and the like trap
/// instead of choosing a value. A result that LLVM leaves undefined where
/// native code does not trap (a zero count of zero with the zero-is-poison
/// flag, `assumeNonNegative` of a negative value), which only SIL reaches,
/// stops the run instead (`Roadmap.md` decision 10).
struct BuiltinError: StopReason {
  let message: String
  let kind: StopKind

  /// A trap of the program, as for division by zero.
  init(message: String) {
    self.message = message
    kind = .trap
  }

  /// A stop at a result that LLVM leaves undefined: `what` names the
  /// builtin and its operands.
  init(undefined what: String) {
    message = "\(what): the result is undefined"
    kind = .limitation
  }
}

/// The semantics of the integer builtins, on values of 1 to 64 bits. They
/// follow LLVM's instructions of the same names, which is what IRGen emits.
enum Builtins {
  static func evaluate(_ op: BuiltinOp, _ args: [IntValue]) throws -> InterpValue {
    switch op {
    case .binary(let b):
      return .int(try binary(b, args[0], args[1]))
    case .overflow(let o):
      let (result, overflowed) = overflow(o, args[0], args[1])
      return .aggregate([.int(result), .int(IntValue(overflowed))])
    case .compare(let c):
      return .int(IntValue(compare(c, args[0], args[1])))
    case .truncate(let width):
      return .int(IntValue(bits: args[0].bits, width: width))
    case .zeroExtend(let width):
      return .int(IntValue(bits: args[0].unsigned, width: width))
    case .signExtend(let width):
      return .int(IntValue(signed: args[0].signed, width: width))
    case .checkedTruncate(let sourceSigned, let resultSigned, let width):
      return checkedTruncate(args[0], sourceSigned: sourceSigned, resultSigned: resultSigned, width: width)
    case .expect:
      return .int(args[0])
    case .assertConfiguration(let value):
      return .int(IntValue(signed: Int64(value), width: 32))
    case .bitCount(let count):
      return .int(try bitCount(count, args))
    case .byteSwap:
      // The decoder admits only widths that are a multiple of 16.
      let w = args[0].effectiveWidth
      return .int(IntValue(bits: args[0].bits.byteSwapped >> UInt64(64 - w), width: w))
    case .assumeNonNegative:
      guard args[0].signed >= 0 else {
        throw BuiltinError(undefined: "assumeNonNegative of \(args[0].signed)")
      }
      return .int(args[0])
    }
  }

  private static func bitCount(_ count: BuiltinOp.BitCount, _ args: [IntValue]) throws -> IntValue {
    let x = args[0]
    let w = x.effectiveWidth
    let n: Int
    switch count {
    case .population:
      n = x.bits.nonzeroBitCount
    case .leadingZeros, .trailingZeros:
      if x.bits == 0 {
        guard !args[1].isTrue else {
          let name = count == .leadingZeros ? "int_ctlz" : "int_cttz"
          throw BuiltinError(undefined: "\(name) of 0 with is_zero_poison set")
        }
        n = w
      } else {
        n = count == .leadingZeros ? x.bits.leadingZeroBitCount - (64 - w) : x.bits.trailingZeroBitCount
      }
    }
    return IntValue(bits: UInt64(n), width: w)
  }

  private static func binary(_ op: BuiltinOp.Binary, _ a: IntValue, _ b: IntValue) throws -> IntValue {
    let w = a.effectiveWidth
    switch op {
    case .add: return IntValue(bits: a.bits &+ b.bits, width: w)
    case .sub: return IntValue(bits: a.bits &- b.bits, width: w)
    case .mul: return IntValue(bits: a.bits &* b.bits, width: w)
    case .and: return IntValue(bits: a.bits & b.bits, width: w)
    case .or: return IntValue(bits: a.bits | b.bits, width: w)
    case .xor: return IntValue(bits: a.bits ^ b.bits, width: w)
    case .shl, .lshr, .ashr:
      guard b.unsigned < UInt64(w) else {
        throw BuiltinError(message: "shift by \(b.unsigned) of an \(w)-bit integer")
      }
      let n = b.unsigned
      switch op {
      case .shl: return IntValue(bits: a.bits << n, width: w)
      case .lshr: return IntValue(bits: a.bits >> n, width: w)
      default: return IntValue(signed: a.signed >> Int64(n), width: w)
      }
    case .sdiv, .srem:
      guard b.signed != 0 else { throw BuiltinError(message: "division by zero") }
      if a.signed == minSigned(w) && b.signed == -1 {
        throw BuiltinError(message: "signed division overflow")
      }
      return IntValue(signed: op == .sdiv ? a.signed / b.signed : a.signed % b.signed, width: w)
    case .udiv, .urem:
      guard b.unsigned != 0 else { throw BuiltinError(message: "division by zero") }
      return IntValue(bits: op == .udiv ? a.unsigned / b.unsigned : a.unsigned % b.unsigned, width: w)
    }
  }

  private static func overflow(_ op: BuiltinOp.Overflow, _ a: IntValue, _ b: IntValue) -> (IntValue, Bool) {
    let w = a.effectiveWidth
    switch op {
    case .sadd, .ssub:
      let (r, wrappedAt64) = op == .sadd ? a.signed.addingReportingOverflow(b.signed)
                                         : a.signed.subtractingReportingOverflow(b.signed)
      let wrapped = IntValue(signed: r, width: w)
      return (wrapped, wrappedAt64 || wrapped.signed != r)
    case .smul:
      let (high, low) = a.signed.multipliedFullWidth(by: b.signed)
      let wrapped = IntValue(bits: low, width: w)
      let fitsIn64 = high == (Int64(bitPattern: low) < 0 ? -1 : 0)
      return (wrapped, !fitsIn64 || wrapped.signed != Int64(bitPattern: low))
    case .uadd:
      let (r, wrappedAt64) = a.unsigned.addingReportingOverflow(b.unsigned)
      let wrapped = IntValue(bits: r, width: w)
      return (wrapped, wrappedAt64 || wrapped.unsigned != r)
    case .usub:
      return (IntValue(bits: a.bits &- b.bits, width: w), b.unsigned > a.unsigned)
    case .umul:
      let (high, low) = a.unsigned.multipliedFullWidth(by: b.unsigned)
      let wrapped = IntValue(bits: low, width: w)
      return (wrapped, high != 0 || wrapped.unsigned != low)
    }
  }

  private static func compare(_ op: BuiltinOp.Compare, _ a: IntValue, _ b: IntValue) -> Bool {
    switch op {
    case .eq: return a.bits == b.bits
    case .ne: return a.bits != b.bits
    case .slt: return a.signed < b.signed
    case .sle: return a.signed <= b.signed
    case .sgt: return a.signed > b.signed
    case .sge: return a.signed >= b.signed
    case .ult: return a.unsigned < b.unsigned
    case .ule: return a.unsigned <= b.unsigned
    case .ugt: return a.unsigned > b.unsigned
    case .uge: return a.unsigned >= b.unsigned
    }
  }

  private static func checkedTruncate(_ a: IntValue, sourceSigned: Bool, resultSigned: Bool,
                                      width: Int) -> InterpValue {
    let result = IntValue(bits: a.bits, width: width)
    let fits: Bool
    switch (sourceSigned, resultSigned) {
    case (true, true): fits = result.signed == a.signed
    case (true, false): fits = a.signed >= 0 && result.unsigned == UInt64(a.signed)
    case (false, true): fits = result.signed >= 0 && UInt64(result.signed) == a.unsigned
    case (false, false): fits = result.unsigned == a.unsigned
    }
    return .aggregate([.int(result), .int(IntValue(!fits))])
  }

  private static func minSigned(_ width: Int) -> Int64 {
    width >= 64 ? Int64.min : -(Int64(1) << Int64(width - 1))
  }
}
