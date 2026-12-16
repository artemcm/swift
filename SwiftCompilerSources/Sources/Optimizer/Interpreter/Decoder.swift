//===--- Decoder.swift - Decode SIL functions for the interpreter ---------===//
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

/// A slot index in a frame. Every SIL value of a function (block arguments and
/// instruction results) gets one slot.
typealias Slot = Int

/// A branch edge: the target block and the slots passed as its arguments.
struct Edge {
  let block: Int
  let arguments: [Slot]
}

/// One decoded instruction. The decoder classifies each SIL instruction once,
/// so the interpreter loop switches on this enum instead of casting SIL
/// instruction classes on every step.
enum Op {
  case integerLiteral(dst: Slot, value: IntValue)
  case functionRef(dst: Slot, function: Function)
  /// `struct` and `tuple`.
  case aggregate(dst: Slot, fields: [Slot])
  /// `struct_extract` and `tuple_extract`.
  case extract(dst: Slot, source: Slot, field: Int)
  case builtin(dst: Slot, op: BuiltinOp, arguments: [Slot])
  case condFail(condition: Slot, message: String)
  case apply(dst: Slot, callee: Slot, arguments: [Slot])
  case branch(Edge)
  case condBranch(condition: Slot, onTrue: Edge, onFalse: Edge)
  case `return`(Slot)
  case unreachable
  /// Instructions without run-time effect at this stage: `debug_value`,
  /// `debug_step`.
  case nop
  /// An instruction the interpreter does not implement yet. Traps when reached.
  case unsupported(String)
}

/// The integer builtins of `include/swift/AST/Builtins.def` that T1 implements.
enum BuiltinOp {
  enum Binary { case add, sub, mul, sdiv, udiv, srem, urem, and, or, xor, shl, lshr, ashr }
  enum Overflow { case sadd, uadd, ssub, usub, smul, umul }
  enum Compare { case eq, ne, slt, sle, sgt, sge, ult, ule, ugt, uge }

  case binary(Binary)
  /// Returns `(result, overflowed)`.
  case overflow(Overflow)
  case compare(Compare)
  /// `trunc`, `zext`, `sext` and their `OrBitCast` forms, to `width` bits.
  case truncate(width: Int)
  case zeroExtend(width: Int)
  case signExtend(width: Int)
  /// The `*_checked_trunc` family: returns `(result, overflowed)`.
  case checkedTruncate(sourceSigned: Bool, resultSigned: Bool, width: Int)
  /// `int_expect`: returns its first argument.
  case expect
  case assertConfiguration(Int)
}

/// A function decoded for the interpreter.
final class DecodedFunction {
  let function: Function
  let slotCount: Int
  /// Per block: the slots of the block's arguments.
  let blockArguments: [[Slot]]
  /// Per block: the decoded instructions.
  let code: [[Op]]
  /// Per block: the SIL instruction each op came from, for diagnostics.
  let instructions: [[Instruction]]

  init(function: Function, slotCount: Int, blockArguments: [[Slot]],
       code: [[Op]], instructions: [[Instruction]]) {
    self.function = function
    self.slotCount = slotCount
    self.blockArguments = blockArguments
    self.code = code
    self.instructions = instructions
  }
}

/// Why a function cannot be interpreted at all.
struct DecodeError: Error {
  let message: String
}

/// Builds a `DecodedFunction`: numbers every value, then rewrites each
/// instruction's operands into slot indices.
struct Decoder {
  private var slots: [ObjectIdentifier: Slot] = [:]
  private var nextSlot = 0
  private let assertConfiguration: Int

  init(assertConfiguration: Int) {
    self.assertConfiguration = assertConfiguration
  }

  static func decode(_ function: Function, assertConfiguration: Int) throws -> DecodedFunction {
    var decoder = Decoder(assertConfiguration: assertConfiguration)
    return try decoder.run(function)
  }

  private mutating func run(_ function: Function) throws -> DecodedFunction {
    // The interpreter runs canonical OSSA (Interpreter/InterpreterMemory.md in
    // the project; the plan's stage choice). Anything else is a stage error,
    // not a missing handler.
    if function.silStage == .raw {
      throw DecodeError(message: "function @\(function.name) is raw SIL; the interpreter runs SIL after the mandatory pipeline")
    }
    if !function.hasOwnership {
      throw DecodeError(message: "function @\(function.name) is not in OSSA; the interpreter runs SIL before ownership lowering")
    }

    var blockArguments: [[Slot]] = []
    for block in function.blocks {
      blockArguments.append(block.arguments.map { number($0) })
      for inst in block.instructions {
        for result in inst.results {
          _ = number(result)
        }
      }
    }

    var code: [[Op]] = []
    var instructions: [[Instruction]] = []
    for block in function.blocks {
      var ops: [Op] = []
      var insts: [Instruction] = []
      for inst in block.instructions {
        ops.append(decode(inst))
        insts.append(inst)
      }
      code.append(ops)
      instructions.append(insts)
    }
    return DecodedFunction(function: function, slotCount: nextSlot, blockArguments: blockArguments,
                           code: code, instructions: instructions)
  }

  private mutating func number(_ value: Value) -> Slot {
    let id = ObjectIdentifier(value)
    if let existing = slots[id] { return existing }
    let slot = nextSlot
    nextSlot += 1
    slots[id] = slot
    return slot
  }

  /// The slot of an operand, or nil for a value defined elsewhere (`undef`).
  private func slot(_ value: Value) -> Slot? {
    slots[ObjectIdentifier(value)]
  }

  private func slots(_ values: some Sequence<Value>) -> [Slot]? {
    var result: [Slot] = []
    for v in values {
      guard let s = slot(v) else { return nil }
      result.append(s)
    }
    return result
  }

  private func edge(_ block: BasicBlock, _ operands: some Sequence<Value>) -> Edge? {
    guard let args = slots(operands) else { return nil }
    return Edge(block: block.index, arguments: args)
  }

  private func decode(_ inst: Instruction) -> Op {
    let unsupported = Op.unsupported("instruction not implemented: `\(Engine.text(of: inst))`")
    switch inst {
    case let i as IntegerLiteralInst:
      guard let value = i.value else {
        return .unsupported("integer literal wider than 64 bits: `\(Engine.text(of: inst))`")
      }
      return .integerLiteral(dst: slot(i)!, value: IntValue(signed: Int64(value),
                                                            width: i.type.canonicalType.builtinIntegerWidth))
    case let i as FunctionRefInst:
      return .functionRef(dst: slot(i)!, function: i.referencedFunction)
    case let i as StructInst:
      guard let fields = slots(i.operands.values) else { return unsupported }
      return .aggregate(dst: slot(i)!, fields: fields)
    case let i as TupleInst:
      guard let fields = slots(i.operands.values) else { return unsupported }
      return .aggregate(dst: slot(i)!, fields: fields)
    case let i as StructExtractInst:
      guard let source = slot(i.operand.value) else { return unsupported }
      return .extract(dst: slot(i)!, source: source, field: i.fieldIndex)
    case let i as TupleExtractInst:
      guard let source = slot(i.operand.value) else { return unsupported }
      return .extract(dst: slot(i)!, source: source, field: i.fieldIndex)
    case let i as BuiltinInst:
      guard let args = slots(i.arguments) else { return unsupported }
      guard let op = builtinOp(i) else {
        return .unsupported("builtin not implemented: \"\(i.name)\"")
      }
      return .builtin(dst: slot(i)!, op: op, arguments: args)
    case let i as CondFailInst:
      guard let condition = slot(i.condition) else { return unsupported }
      return .condFail(condition: condition, message: i.message.string)
    case let i as ApplyInst:
      guard let callee = slot(i.callee), let args = slots(i.arguments) else { return unsupported }
      return .apply(dst: slot(i)!, callee: callee, arguments: args)
    case let i as BranchInst:
      guard let e = edge(i.targetBlock, i.operands.values) else { return unsupported }
      return .branch(e)
    case let i as CondBranchInst:
      let values = Array(i.operands.values)
      let trueCount = i.trueBlock.arguments.count
      guard let condition = slot(i.condition),
            let onTrue = edge(i.trueBlock, values[1 ..< 1 + trueCount]),
            let onFalse = edge(i.falseBlock, values[(1 + trueCount)...]) else {
        return unsupported
      }
      return .condBranch(condition: condition, onTrue: onTrue, onFalse: onFalse)
    case let i as ReturnInst:
      guard let value = slot(i.returnedValue) else { return unsupported }
      return .return(value)
    case is UnreachableInst:
      return .unreachable
    case is DebugValueInst, is DebugStepInst:
      return .nop
    default:
      return unsupported
    }
  }

  private func builtinOp(_ i: BuiltinInst) -> BuiltinOp? {
    let resultWidth = i.type.canonicalType.builtinIntegerWidth
    switch i.id {
    case .Add: return .binary(.add)
    case .Sub: return .binary(.sub)
    case .Mul: return .binary(.mul)
    case .SDiv: return .binary(.sdiv)
    case .UDiv: return .binary(.udiv)
    case .SRem: return .binary(.srem)
    case .URem: return .binary(.urem)
    case .And: return .binary(.and)
    case .Or: return .binary(.or)
    case .Xor: return .binary(.xor)
    case .Shl: return .binary(.shl)
    case .LShr: return .binary(.lshr)
    case .AShr: return .binary(.ashr)
    case .SAddOver: return .overflow(.sadd)
    case .UAddOver: return .overflow(.uadd)
    case .SSubOver: return .overflow(.ssub)
    case .USubOver: return .overflow(.usub)
    case .SMulOver: return .overflow(.smul)
    case .UMulOver: return .overflow(.umul)
    case .ICMP_EQ: return .compare(.eq)
    case .ICMP_NE: return .compare(.ne)
    case .ICMP_SLT: return .compare(.slt)
    case .ICMP_SLE: return .compare(.sle)
    case .ICMP_SGT: return .compare(.sgt)
    case .ICMP_SGE: return .compare(.sge)
    case .ICMP_ULT: return .compare(.ult)
    case .ICMP_ULE: return .compare(.ule)
    case .ICMP_UGT: return .compare(.ugt)
    case .ICMP_UGE: return .compare(.uge)
    case .Trunc, .TruncOrBitCast: return resultWidth > 0 ? .truncate(width: resultWidth) : nil
    case .ZExt, .ZExtOrBitCast: return resultWidth > 0 ? .zeroExtend(width: resultWidth) : nil
    case .SExt, .SExtOrBitCast: return resultWidth > 0 ? .signExtend(width: resultWidth) : nil
    case .SToSCheckedTrunc, .SToUCheckedTrunc, .UToUCheckedTrunc, .UToSCheckedTrunc:
      // The result is a tuple (IntN, Int1).
      guard let width = i.type.tupleElements.first?.canonicalType.builtinIntegerWidth, width > 0 else {
        return nil
      }
      let sourceSigned = i.id == .SToSCheckedTrunc || i.id == .SToUCheckedTrunc
      let resultSigned = i.id == .SToSCheckedTrunc || i.id == .UToSCheckedTrunc
      return .checkedTruncate(sourceSigned: sourceSigned, resultSigned: resultSigned, width: width)
    case .Expect: return .expect
    case .AssertConf: return .assertConfiguration(assertConfiguration)
    default: return nil
    }
  }
}
