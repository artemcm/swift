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
// For the cases of `BuiltinInst.ID`, which is the C++ enum
// `BridgedInstruction.BuiltinValueKind`. The only bridging import of the
// module (test/SILOptimizer/interpreter/safety_audit.test).
import SILBridging

/// A slot index in a frame. Every SIL value of a function (block arguments and
/// instruction results) gets one slot.
typealias Slot = Int

/// A branch edge: the target block and the slots passed as its arguments.
struct Edge {
  let block: Int
  let arguments: [Slot]
  /// Whether an argument is one of the target's own block arguments, as in
  /// a swap, so that the copy must read every argument before it writes one
  /// (`Engine.enter`).
  var overlapsTarget = false
}

/// One decoded instruction. The decoder classifies each SIL instruction once,
/// so the interpreter loop switches on this enum instead of casting SIL
/// instruction classes on every step.
enum Op {
  // Values
  case integerLiteral(dst: Slot, value: IntValue)
  case floatLiteral(dst: Slot, value: FloatValue)
  case stringLiteral(dst: Slot, bytes: [UInt8])
  case functionRef(dst: Slot, function: Function)
  /// `struct` and `tuple`.
  case aggregate(dst: Slot, fields: [Slot])
  /// `struct_extract` and `tuple_extract`.
  case extract(dst: Slot, source: Slot, field: Int)
  /// `destructure_struct` and `destructure_tuple`: one result per field.
  case destructure(results: [Slot], source: Slot)
  case enumValue(dst: Slot, caseIndex: Int, payload: Slot?)
  case uncheckedEnumData(dst: Slot, source: Slot, caseIndex: Int)
  /// `select_enum`: the result for the source's case, or the default.
  case selectEnum(dst: Slot, source: Slot, cases: [Int: Slot], defaultResult: Slot?)
  /// A metatype in the frame's generic context; substituted when executed.
  case metatype(dst: Slot, type: CanonicalType)
  /// `value_metatype`: `metatype`'s, once the engine has checked that the
  /// substituted type's dynamic type is its static one.
  case valueMetatype(dst: Slot, type: CanonicalType)
  case witnessMethod(dst: Slot, conformance: Conformance, member: DeclRef)
  case builtin(dst: Slot, op: BuiltinOp, arguments: [Slot])
  case floatBuiltin(dst: Slot, op: FloatBuiltinOp, arguments: [Slot])
  /// `ptrtoint_Word`: a word that keeps its pointer.
  case pointerToWord(dst: Slot, source: Slot)
  /// `inttoptr_Word` of a word made by `ptrtoint_Word`: the pointer again.
  case wordToPointer(dst: Slot, source: Slot)
  /// `is_same_metatype`.
  case sameMetatype(dst: Slot, lhs: Slot, rhs: Slot)
  /// `getEnumTag`: the runtime tag of an enum value, or of the enum at an
  /// address, which numbers the cases with a payload first. `type` is the
  /// enum type in the frame's generic context.
  case enumTag(dst: Slot, source: Slot, type: CanonicalType)
  /// `targetOSVersionAtLeast`, `targetVariantOSVersionAtLeast` and
  /// `targetOSVersionOrVariantOSVersionAtLeast`, answered for the deployment
  /// target.
  case osVersionAtLeast(dst: Slot, arguments: [Slot], query: OSVersionQuery)
  /// `sizeof`, `strideof` and `alignof` of a type in the frame's generic
  /// context, from IRGen's type layout.
  /// `width`: the bits of the result, `Builtin.Word`.
  case layout(dst: Slot, query: LayoutQuery, type: CanonicalType, width: Int)
  /// Instructions that pass their operand on unchanged here: ownership
  /// (`copy_value`, `explicit_copy_value`, `begin_borrow`, `borrowed`,
  /// `move_value`), `drop_deinit` (the destroy or destructure of its result,
  /// which the decoder knows by its operand, runs no deinit of the type
  /// itself), statically enforced
  /// `begin_access`, `init_existential_metatype`, function conversions
  /// (`thin_to_thick_function`, `convert_function`,
  /// `convert_escape_to_noescape`: a closure that may not escape is the same
  /// closure), `mark_dependence` (a dependence only constrains lifetimes,
  /// which the interpreter does not model), and ownership-only conversions
  /// (`unchecked_ownership`, `unchecked_ownership_conversion`).
  case forward(dst: Slot, source: Slot)
  /// A value the decoder knows: `willThrow`'s `()`, and the value of
  /// `zeroInitializer` without an operand.
  case constant(dst: Slot, value: InterpValue)
  /// `zeroInitializer` of the memory at `address`: writes `value`, all zero
  /// bits, there, as IRGen's memset does, without destroying what the memory
  /// held; the result is `()`.
  case zeroMemory(dst: Slot, address: Slot, value: InterpValue)
  /// `unchecked_trivial_bit_cast`, `unchecked_bitwise_cast`, and
  /// `unchecked_value_cast`: the result built from the operand's leaves, as
  /// `BitCast.result(_:from:in:)` matched the two layouts.
  case bitCast(dst: Slot, source: Slot, result: BitCast)
  /// `unchecked_addr_cast`: forwards the address if the two types are the
  /// same in the frame's generic context. Reinterpreting memory as another
  /// type needs byte views, which the interpreter does not have yet.
  case addressCast(dst: Slot, source: Slot, from: CanonicalType, to: CanonicalType)
  /// `address_to_pointer`: a raw pointer to the address, at byte offset 0,
  /// that keeps `type`, the type of the value there.
  case addressToPointer(dst: Slot, address: Slot, type: CanonicalType)
  /// `pointer_to_address`: the address of a pointer that
  /// `address_to_pointer` made, if `type` is the type it keeps in the
  /// frame's generic context; reading memory as another type, or through a
  /// pointer made another way, needs byte views.
  case pointerToAddress(dst: Slot, pointer: Slot, type: CanonicalType)
  /// A `begin_access [dynamic]`: checked against the open dynamic accesses,
  /// as the runtime's exclusivity checking does, then forwards the address.
  /// An access that is not `tracked` (`[no_nested_conflict]`) is checked
  /// but not recorded.
  case beginAccess(dst: Slot, source: Slot, modify: Bool, tracked: Bool)
  /// The `end_access` of a `begin_access [dynamic]`.
  case endAccess(access: Slot)

  // Memory
  /// `cxxCheck`: the type, if the memory may hold a C++ value whose copies
  /// and destroys run C++ code (`Decoder.cxxValue`), which the engine checks
  /// with the frame's generic arguments.
  case allocStack(dst: Slot, cxxCheck: CanonicalType?)
  case deallocStack(address: Slot)
  /// `cxxCheck`: as for `allocStack`.
  case allocGlobal(GlobalVariable, cxxCheck: CanonicalType?)
  /// `onceToken`: whether the global is a lazy global's once token
  /// (`isOnceToken`), whose storage starts as zero.
  case globalAddr(dst: Slot, global: GlobalVariable, onceToken: Bool)
  case project(dst: Slot, base: Slot, component: PathComponent)
  case load(dst: Slot, address: Slot, take: Bool)
  /// `select_enum_addr`: `select_enum` on the enum at the address.
  case selectEnumAddr(dst: Slot, address: Slot, cases: [Int: Slot], defaultResult: Slot?)
  /// `destroyed`: for a `store [assign]` of a noncopyable type, the type of
  /// the value it destroys, whose deinits the engine finds first and runs
  /// after the store.
  case store(source: Slot, address: Slot, destroyed: DeinitCheck?)
  /// `store_borrow`: writes the value at the address, an `alloc_stack`, and
  /// gives the address. The copy in memory stays its source's, so nothing
  /// destroys it: `end_borrow` does nothing, and `dealloc_stack` follows.
  case storeBorrow(dst: Slot, source: Slot, address: Slot)
  /// `destroyed`: for a `copy_addr` that assigns rather than initializes its
  /// destination, as for `store`, but the engine runs the deinits in place,
  /// before the copy.
  case copyAddr(source: Slot, destination: Slot, take: Bool, destroyed: DeinitCheck?)
  /// `destroyed`: the type of a noncopyable value, whose deinits the engine
  /// finds first and runs in place, before the memory is uninitialized; nil
  /// for a copyable one.
  case destroyAddr(address: Slot, destroyed: DeinitCheck?)
  /// A `destroy_value` of a noncopyable type, whose deinits the engine
  /// runs; of a `drop_deinit` result, its fields' alone. (Other destroys of
  /// values are `nop`s.)
  case destroyValue(source: Slot, type: DeinitCheck, ownDeinitDropped: Bool)
  case injectEnum(address: Slot, caseIndex: Int)

  // Calls and control flow
  case condFail(condition: Slot, message: String)
  case apply(dst: Slot, callee: Slot, arguments: [Slot], site: Instruction, substitutions: SubstitutionMap)
  /// `builtin "once"` and `"onceWithContext"`: the first time the token
  /// that `token` points to is used, calls `initializer` with `context`
  /// (`once` passes none), and never again.
  case once(dst: Slot, token: Slot, initializer: Slot, context: Slot?, site: Instruction)
  /// `try_apply`: like `apply`, but a return continues at `normal` with the
  /// result as its argument, and a throw at `error`.
  case tryApply(callee: Slot, arguments: [Slot], site: Instruction, substitutions: SubstitutionMap,
                normal: Int, error: Int)
  /// `owned`: the captures the closure's context owns that may run a deinit
  /// when the context is released, which the engine checks first; with
  /// `defersOwned`, for an on-stack closure called at most once, where the
  /// closure is destroyed without a call taking them. `moved`: the indices
  /// in `arguments` of the addresses whose values the context owns, which
  /// the engine moves into the context. (Boxed, so that its fields do not
  /// make every op larger.)
  indirect case partialApply(dst: Slot, callee: Slot, arguments: [Slot], site: Instruction,
                             substitutions: SubstitutionMap, owned: [OwnedCapture], defersOwned: Bool,
                             moved: [Int])
  case beginApply(yields: [Slot], token: Slot, callee: Slot, arguments: [Slot],
                  site: Instruction, substitutions: SubstitutionMap)
  case endApply(dst: Slot, token: Slot)
  case abortApply(token: Slot)
  case yield(values: [Slot], resume: Int, unwind: Int)
  case unwind
  case branch(Edge)
  case condBranch(condition: Slot, onTrue: Edge, onFalse: Edge)
  /// `defaultTakesPayload`: the default block stands for the one case not
  /// listed and, in OSSA, takes that case's payload rather than the enum.
  case switchEnum(source: Slot, cases: [Int: Int], defaultBlock: Int?, defaultTakesPayload: Bool)
  /// `switch_enum_addr`: like `switch_enum` on the value at an address; its
  /// destination blocks take no arguments.
  case switchEnumAddr(address: Slot, cases: [Int: Int], defaultBlock: Int?)
  case `return`(Slot)
  /// `throw` with the error value, or `throw_addr` (nil) after the error was
  /// written to the indirect error result.
  case `throw`(Slot?)
  case unreachable
  /// A builtin that ends the program, such as `errorInMain` (an error thrown
  /// out of top-level code).
  case trap(String)
  /// Instructions without run-time effect here: debug info, the ends of
  /// static accesses, borrows and lifetimes, `mark_dependence_addr`, and
  /// destroys of copyable values (no classes yet) and dead-end ones
  /// (`destroy_value [dead_end]`).
  case nop
  /// An instruction the interpreter does not implement yet, or one whose
  /// operands it does not model (such as 128-bit integers). Stops the run as
  /// a limitation of the interpreter when reached; the stop's message adds
  /// the instruction's text. `category` is what the stop is about.
  case unsupported(String, category: StopCategory = .decoder)
}


/// The integer builtins of `include/swift/AST/Builtins.def` the interpreter
/// implements.
enum BuiltinOp {
  enum Binary { case add, sub, mul, sdiv, udiv, srem, urem, and, or, xor, shl, lshr, ashr }
  enum Overflow { case sadd, uadd, ssub, usub, smul, umul }
  enum Compare { case eq, ne, slt, sle, sgt, sge, ult, ule, ugt, uge }
  enum BitCount { case population, leadingZeros, trailingZeros }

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
  /// `int_ctpop`, `int_ctlz`, and `int_cttz`: the number of bits set, of
  /// leading zeros, or of trailing zeros, at the operand's width. The zero
  /// counts' second operand says whether a zero operand is poison.
  case bitCount(BitCount)
  /// `int_bswap`: the operand's bytes in reverse order.
  case byteSwap
  /// `assumeNonNegative`: returns its operand, which is not negative.
  case assumeNonNegative

  /// The number of operands the builtin takes. (The overflow builtins'
  /// third says whether to check for overflow; the interpreter always does.)
  var operandCount: Int {
    switch self {
    case .binary, .compare, .expect, .bitCount(.leadingZeros), .bitCount(.trailingZeros): return 2
    case .overflow: return 3
    case .truncate, .zeroExtend, .signExtend, .checkedTruncate, .bitCount(.population), .byteSwap,
         .assumeNonNegative:
      return 1
    case .assertConfiguration: return 0
    }
  }

  /// Whether the builtin's first two operands have one type, which the SIL
  /// verifier does not check. (The interpreter computes at the first's.)
  var takesOperandsOfOneType: Bool {
    switch self {
    case .binary, .overflow, .compare, .expect: return true
    default: return false
    }
  }

  /// The type of the value the builtin gives at its operand's type, which
  /// the SIL verifier does not check: its result's, or for an overflow
  /// builtin its result's first element's; nil if the result has a type of
  /// its own.
  func operandTypedResult(of type: SIL.`Type`) -> SIL.`Type`? {
    switch self {
    case .binary, .expect, .bitCount, .byteSwap, .assumeNonNegative:
      return type
    case .overflow:
      return type.isTuple && type.tupleElements.count == 2 ? type.tupleElements[0] : nil
    default:
      return nil
    }
  }
}

extension Op {
  /// Whether executing the op can leave the instruction without reaching the
  /// end of the loop body: a transfer of control, a call that pushes a frame,
  /// including a destroy's calls of deinits, or a stop. The trace prints
  /// these instructions before they run.
  var leavesInstruction: Bool {
    switch self {
    case .apply, .tryApply, .beginApply, .endApply, .abortApply, .yield, .unwind, .once,
         .branch, .condBranch, .switchEnum, .switchEnumAddr, .return, .throw,
         .unreachable, .trap, .condFail, .unsupported, .beginAccess,
         .store(_, _, _?), .copyAddr(_, _, _, _?), .destroyAddr(_, _?), .destroyValue:
      return true
    default:
      return false
    }
  }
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
  /// Per block and instruction: the slots of the instruction's results, for
  /// traces.
  let results: [[[Slot]]]

  /// Each instruction's SIL text, made when first needed. Printing an
  /// instruction numbers the values of its whole function, so the text is
  /// made once per instruction, not once per step.
  private var texts: [ObjectIdentifier: String] = [:]

  init(function: Function, slotCount: Int, blockArguments: [[Slot]],
       code: [[Op]], instructions: [[Instruction]], results: [[[Slot]]]) {
    self.function = function
    self.slotCount = slotCount
    self.blockArguments = blockArguments
    self.code = code
    self.instructions = instructions
    self.results = results
  }

  func text(of inst: Instruction) -> String {
    let id = ObjectIdentifier(inst)
    if let text = texts[id] { return text }
    let text = instructionText(inst)
    texts[id] = text
    return text
  }
}

/// An instruction as SIL text: its first line that is not a comment (the
/// printer puts `// function_ref <name>` above a `function_ref`), without
/// the trailing `// user:` comment. A ` //` inside a string literal is not a
/// comment.
func instructionText(_ inst: Instruction) -> String {
  let line = inst.description.split(separator: "\n")
    .first(where: { !$0.drop(while: { $0 == " " }).hasPrefix("//") }).map(String.init) ?? ""
  var end = line.endIndex
  var inString = false
  var escaped = false
  for index in line.indices {
    let c = line[index]
    if inString {
      if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
    } else if c == "\"" {
      inString = true
    } else if line[index...].hasPrefix(" //") {
      end = index
      break
    }
  }
  let body = line[..<end]
  let start = body.firstIndex(where: { $0 != " " }) ?? body.endIndex
  let last = body.lastIndex(where: { $0 != " " }).map { body.index(after: $0) } ?? start
  return String(body[start..<max(start, last)])
}

/// A capture that a closure's context owns: its slot, its type in the
/// function's generic context, and whether the slot holds the address of the
/// value (an `@in` or `@in_guaranteed` capture) rather than the value.
struct OwnedCapture {
  let slot: Slot
  let type: DeinitCheck
  let isAddress: Bool
}

/// The type of a value whose deinits a destroy runs: a noncopyable
/// type, lowered; or a generic type, which the engine lowers in each
/// activation, since it may stand for a copyable type there.
enum DeinitCheck {
  case concrete(SIL.`Type`)
  case generic(CanonicalType)
}

/// A global's static initializer, decoded: its ops in order, and the slot of
/// its value.
struct DecodedInitializer {
  let slotCount: Int
  let ops: [Op]
  let result: Slot
}

/// Why a function cannot be interpreted at all.
struct DecodeError: StopReason {
  let message: String
  var kind: StopKind { .limitation }
  var category: StopCategory { .decoder }
}

/// Builds a `DecodedFunction`: numbers every value, then rewrites each
/// instruction's operands into slot indices.
struct Decoder {
  private var slots: [ObjectIdentifier: Slot] = [:]
  private var blockIndices: [ObjectIdentifier: Int] = [:]
  private var nextSlot = 0
  /// The function being decoded; nil for a static initializer.
  private let function: Function?
  private let assertConfiguration: Int
  /// The `begin_access` instructions that compiled code checks at run time
  /// (`InterpreterHost.checksAtRunTime(_:)`), asked once each before the
  /// function is decoded, for them and their `end_access` instructions.
  private var checkedAccesses: Set<ObjectIdentifier> = []

  private init(function: Function?, assertConfiguration: Int) {
    self.function = function
    self.assertConfiguration = assertConfiguration
  }

  static func decode(_ function: Function, assertConfiguration: Int,
                     checksAtRunTime: (BeginAccessInst) -> Bool) throws -> DecodedFunction {
    var decoder = Decoder(function: function, assertConfiguration: assertConfiguration)
    return try decoder.run(function, checksAtRunTime: checksAtRunTime)
  }

  /// Decodes `global`'s static initializer with the same decoder as function
  /// bodies, so that both give each instruction the same meaning.
  static func decodeInitializer(of global: GlobalVariable, assertConfiguration: Int) -> DecodedInitializer? {
    guard let instructions = global.staticInitializerInstructions else { return nil }
    // A static initializer has no accesses.
    var decoder = Decoder(function: nil, assertConfiguration: assertConfiguration)
    var last: Slot? = nil
    for inst in instructions {
      for result in inst.results {
        last = decoder.number(result)
      }
    }
    guard let result = last else { return nil }
    let ops = instructions.map { decoder.decodeOrUnsupported($0) }
    return DecodedInitializer(slotCount: decoder.nextSlot, ops: ops, result: result)
  }

  /// Whether the compiler takes `function` for an OS version query
  /// (`parseOSVersionQuerySemanticsAttr`): its attribute names the kind, as
  /// the type checker spells it on the standard library's query functions,
  /// and their clones keep it. `@_semantics("availability.osversion")` alone
  /// is not one.
  private static func isOSVersionQuery(_ function: Function) -> Bool {
    function.hasSemanticsAttribute("availability.osversion(isOSVersionAtLeast)") ||
      function.hasSemanticsAttribute("availability.osversion(isVariantOSVersionAtLeast)") ||
      function.hasSemanticsAttribute("availability.osversion(isOSVersionAtLeastOrVariantVersionAtLeast)")
  }

  private mutating func run(_ function: Function,
                            checksAtRunTime: (BeginAccessInst) -> Bool) throws -> DecodedFunction {
    // The interpreter runs canonical OSSA (the plan's stage choice). Anything
    // else is a stage error, not a missing handler.
    if function.silStage == .raw {
      throw DecodeError(message: "function @\(function.name) is raw SIL; the interpreter runs SIL after the mandatory pipeline")
    }
    if !function.hasOwnership {
      throw DecodeError(message: "function @\(function.name) is not in OSSA; the interpreter runs SIL before ownership lowering")
    }
    // A library's OS version query function is answered by a shim, as the
    // library a native run uses answers it; this build's body can answer
    // otherwise (its `_stdlib_isOSVersionAtLeast_AEIC` answers true for 9999
    // before it asks the OS, where the SDK's asks), so the body of one with
    // no shim is not run. The program's own such function runs, as it does
    // natively.
    if function.wasDeserializedCanonical && Decoder.isOSVersionQuery(function) {
      throw DecodeError(message: "function @\(function.name) is an OS version query with no shim")
    }

    // Slots are numbered as the SIL printer numbers values, so that slot N
    // is `%N` in printed SIL and in traces: block arguments, then each
    // instruction's results, block by block, where an instruction without
    // results takes a number of its own (`// id: %N`), left unused here.
    var blockArguments: [[Slot]] = []
    var instructions: [[Instruction]] = []
    var results: [[[Slot]]] = []
    for (index, block) in function.blocks.enumerated() {
      // The verifier requires a terminator at the end of each block; without
      // one (-sil-verify-none) the run would go on past the block's end.
      guard block.instructions.last is TermInst else {
        throw DecodeError(message: "bb\(index) of @\(function.name) does not end in a terminator")
      }
      blockIndices[ObjectIdentifier(block)] = index
      blockArguments.append(block.arguments.map { number($0) })
      var blockInstructions: [Instruction] = []
      var blockResults: [[Slot]] = []
      for inst in block.instructions {
        if let access = inst as? BeginAccessInst, checksAtRunTime(access) {
          checkedAccesses.insert(ObjectIdentifier(access))
        }
        if inst.results.isEmpty {
          nextSlot += 1
        }
        blockInstructions.append(inst)
        blockResults.append(inst.results.map { number($0) })
      }
      instructions.append(blockInstructions)
      results.append(blockResults)
    }

    // Every value has its slot before any operand is decoded.
    let code = instructions.map { $0.map { decodeOrUnsupported($0) } }
    return DecodedFunction(function: function, slotCount: nextSlot, blockArguments: blockArguments,
                           code: code, instructions: instructions, results: results)
  }

  private mutating func number(_ value: any Value) -> Slot {
    let id = ObjectIdentifier(value)
    if let existing = slots[id] { return existing }
    let slot = nextSlot
    nextSlot += 1
    slots[id] = slot
    return slot
  }

  /// An operand whose value is not defined in this function (`undef`).
  private struct UndefinedOperand: Error {}

  private func slot(_ value: any Value) throws -> Slot {
    guard let s = slots[ObjectIdentifier(value)] else { throw UndefinedOperand() }
    return s
  }

  private func slots(_ values: some Sequence<any Value>) throws -> [Slot] {
    try values.map { try slot($0) }
  }

  /// `copy_addr`, and `explicit_copy_addr`, which copies the same way.
  private func copyAddr(_ i: some SourceDestAddrInstruction) throws -> Op {
    .copyAddr(source: try slot(i.sourceOperand.value), destination: try slot(i.destinationOperand.value),
              take: i.isTakeOfSource,
              destroyed: i.isInitializationOfDestination ? nil : Decoder.deinitCheck(i.destinationOperand.value.type))
  }

  /// A bit cast, if the result's layout is the operand's, or the part of it
  /// at offset 0, leaf for leaf (`BitCast`).
  private func bitCast(_ i: some UnaryInstruction & SingleValueInstruction) throws -> Op? {
    guard let function else { return nil }
    let (from, to) = (i.operand.value.type, i.type)
    guard let result = BitCast.result(to, from: from, in: function) else {
      return .unsupported("a bit cast from \(from) to \(to) that the interpreter cannot do field by field",
                          category: .memory)
    }
    return .bitCast(dst: try slot(i), source: try slot(i.operand.value), result: result)
  }

  /// The block's index in the function, from a map built once (the
  /// `BasicBlock.index` property scans the function's blocks).
  private func index(of block: BasicBlock) -> Int {
    blockIndices[ObjectIdentifier(block)] ?? block.index
  }

  private func edge(_ block: BasicBlock, _ operands: some Sequence<any Value>) throws -> Edge {
    // The verifier checks what a branch passes; without it (-sil-verify-none)
    // a value of another type could grow without bound around a loop.
    let values = Array(operands)
    guard values.count == block.arguments.count,
          zip(values, block.arguments).allSatisfy({ $0.type == $1.type }) else {
      let passed = values.map { "\($0.type)" }.joined(separator: ", ")
      let taken = block.arguments.map { "\($0.type)" }.joined(separator: ", ")
      throw DecodeError(message: "branch passes (\(passed)) to a block that takes (\(taken))")
    }
    let arguments = try slots(values)
    let targets = try block.arguments.map { try slot($0) }
    return Edge(block: index(of: block), arguments: arguments,
                overlapsTarget: arguments.contains { targets.contains($0) })
  }

  /// The results of a `select_enum` or `select_enum_addr`: each case's, by
  /// the case's index in its enum, and the default's.
  private func selectResults(_ i: SelectEnumInstBase) throws -> (cases: [Int: Slot], defaultResult: Slot?) {
    var cases: [Int: Slot] = [:]
    for index in 0 ..< i.numCases {
      cases[i.caseIndex(of: index)] = try slot(i.result(of: index))
    }
    return (cases, try i.defaultResult.map { try slot($0) })
  }

  private func decodeOrUnsupported(_ inst: Instruction) -> Op {
    do {
      return try decode(inst) ?? .unsupported("instruction not implemented", category: .instruction)
    } catch let error as DecodeError {
      // stop-coverage: passes on a DecodeError's message; each is listed at its own site
      return .unsupported(error.message)
    } catch {
      return .unsupported("operand defined outside the function")
    }
  }

  private func decode(_ inst: Instruction) throws -> Op? {
    switch inst {
    // Values
    case let i as IntegerLiteralInst:
      guard let value = Decoder.integerValue(i) else {
        return .unsupported("integer literal wider than 64 bits")
      }
      return .integerLiteral(dst: try slot(i), value: value)
    case let i as FloatLiteralInst:
      let width = i.type.canonicalType.builtinFloatWidth
      guard width == 32 || width == 64 else {
        return .unsupported("\(width)-bit floating point")
      }
      return .floatLiteral(dst: try slot(i), value: FloatValue(bits: i.bitPattern, width: width))
    case let i as StringLiteralInst:
      switch i.encoding {
      case .Bytes, .UTF8, .UTF8_OSLOG:
        // The literal's bytes as they are; going through String would
        // replace invalid UTF-8 in a `bytes` literal.
        let value = i.value
        return .stringLiteral(dst: try slot(i), bytes: (0..<value.count).map { value[$0] })
      case .ObjCSelector:
        return .unsupported("Objective-C selector literal")
      }
    case let i as FunctionRefInst:
      return .functionRef(dst: try slot(i), function: i.referencedFunction)
    case let i as StructInst:
      // The verifier checks the operands' types (a static initializer's
      // values, which have no function, are checked by it alone).
      if let function, let fields = i.type.getNominalFields(in: function),
         fields.count != i.operands.count || !zip(i.operands.values, fields).allSatisfy({ $0.type == $1 }) {
        let given = i.operands.values.map { "\($0.type)" }.joined(separator: ", ")
        throw DecodeError(message: "struct \(i.type) of (\(given)), which are not its fields' types")
      }
      return .aggregate(dst: try slot(i), fields: try slots(i.operands.values))
    case let i as TupleInst:
      return .aggregate(dst: try slot(i), fields: try slots(i.operands.values))
    case let i as StructExtractInst:
      return .extract(dst: try slot(i), source: try slot(i.operand.value), field: i.fieldIndex)
    case let i as TupleExtractInst:
      return .extract(dst: try slot(i), source: try slot(i.operand.value), field: i.fieldIndex)
    case let i as DestructureStructInst:
      // Destructuring a struct that has a deinit would skip the deinit; the
      // verifier requires a drop_deinit first, whose result is a value whose
      // own deinit no destroy runs, so only unverified SIL stops here.
      if i.struct.type.isValueTypeWithDeinit && !Decoder.isDropDeinitResult(i.struct) {
        return .unsupported("destructuring \(i.struct.type.canonicalType.printedName), which has a deinit, without drop_deinit")
      }
      return .destructure(results: try slots(i.results), source: try slot(i.struct))
    case let i as DestructureTupleInst:
      return .destructure(results: try slots(i.results), source: try slot(i.tuple))
    case let i as EnumInst:
      if let function, i.payload?.type != i.type.getEnumCasePayload(of: i.caseIndex, in: function) {
        let given = i.payload.map { "a \($0.type) payload" } ?? "no payload"
        throw DecodeError(message: "enum case \(i.caseIndex) of \(i.type) with \(given), which is not its payload")
      }
      return .enumValue(dst: try slot(i), caseIndex: i.caseIndex, payload: try i.payload.map { try slot($0) })
    case let i as UncheckedEnumDataInst:
      return .uncheckedEnumData(dst: try slot(i), source: try slot(i.operand.value), caseIndex: i.caseIndex)
    case let i as SelectEnumInst:
      let (dst, source, results) = (try slot(i), try slot(i.enumOperand.value), try selectResults(i))
      return .selectEnum(dst: dst, source: source, cases: results.cases, defaultResult: results.defaultResult)
    case let i as SelectEnumAddrInst:
      let (dst, address, results) = (try slot(i), try slot(i.enumAddress.value), try selectResults(i))
      return .selectEnumAddr(dst: dst, address: address, cases: results.cases, defaultResult: results.defaultResult)
    case let i as MetatypeInst:
      return .metatype(dst: try slot(i), type: i.type.canonicalType)
    case let i as ValueMetatypeInst:
      // type(of:): the metatype of the operand's dynamic type. A value type's
      // is its static type, so the operand is not read, as natively
      // (swift_getDynamicType reads only a class instance or a metatype).
      return .valueMetatype(dst: try slot(i), type: i.type.canonicalType)
    case let i as WitnessMethodInst:
      return .witnessMethod(dst: try slot(i), conformance: i.conformance, member: i.member)
    case let i as BuiltinInst:
      // A builtin's kind comes from its function's module, and an instruction
      // of a static initializer has no function.
      guard function != nil else {
        return .unsupported("builtin in a static initializer")
      }
      if let unmodeled = Decoder.unmodeledType(of: i) {
        // stop-coverage: passes on unmodeledType's message, which unmodeled.sil checks
        return .unsupported(unmodeled)
      }
      switch i.id {
      case .GetEnumTag:
        try Decoder.checkOperandCount(of: i, 1)
        let source = i.arguments[0]
        let type = i.substitutionMap.replacementTypes.first?.canonical ?? source.type.canonicalType
        return .enumTag(dst: try slot(i), source: try slot(source), type: type)
      case .TargetOSVersionAtLeast, .TargetVariantOSVersionAtLeast, .TargetOSVersionOrVariantOSVersionAtLeast:
        let query: OSVersionQuery = switch i.id {
          case .TargetOSVersionAtLeast: .targetVersion
          case .TargetVariantOSVersionAtLeast: .variantVersion
          default: .osVersionOrVariantVersion
        }
        return .osVersionAtLeast(dst: try slot(i), arguments: try slots(i.arguments), query: query)
      case .Sizeof, .Strideof, .Alignof:
        guard let type = i.substitutionMap.replacementTypes.first else {
          break  // Not implemented, below.
        }
        let query: LayoutQuery = switch i.id {
          case .Sizeof: .size
          case .Strideof: .stride
          default: .alignment
        }
        return .layout(dst: try slot(i), query: query, type: type.canonical,
                       width: i.type.canonicalType.builtinIntegerWidth)
      case .PtrToInt:
        try Decoder.checkOperandCount(of: i, 1)
        return .pointerToWord(dst: try slot(i), source: try slot(i.arguments[0]))
      case .IntToPtr:
        try Decoder.checkOperandCount(of: i, 1)
        return .wordToPointer(dst: try slot(i), source: try slot(i.arguments[0]))
      case .IsSameMetatype:
        try Decoder.checkOperandCount(of: i, 2)
        return .sameMetatype(dst: try slot(i), lhs: try slot(i.arguments[0]), rhs: try slot(i.arguments[1]))
      case .Once, .OnceWithContext:
        // `once(token, initializer)`, and `onceWithContext(token,
        // initializer, context)`, whose context the initializer takes.
        let withContext = i.id == .OnceWithContext
        try Decoder.checkOperandCount(of: i, withContext ? 3 : 2)
        return .once(dst: try slot(i), token: try slot(i.arguments[0]), initializer: try slot(i.arguments[1]),
                     context: withContext ? try slot(i.arguments[2]) : nil, site: i)
      case .ErrorInMain:
        try Decoder.checkOperandCount(of: i, 1)
        return .trap(Shim.errorInMainMessage)
      case .UnexpectedError:
        try Decoder.checkOperandCount(of: i, 1)
        return .trap(Shim.unexpectedErrorMessage)
      case .WillThrow:
        // swift_willThrow, the runtime's hook for a thrown error, which does
        // nothing unless a debugger has set it, so nothing reads the error.
        try Decoder.checkOperandCount(of: i, 1)
        return .constant(dst: try slot(i), value: .aggregate([]))
      case .ZeroInitializer:
        // All zero bits: of the result, as IRGen gives each of its scalars a
        // null value, or of the memory at the operand, which IRGen memsets.
        guard let function else { return nil }
        if i.arguments.count > 1 {
          try Decoder.checkOperandCount(of: i, 1)
        }
        let type = i.arguments.first?.type.objectType ?? i.type
        guard let zero = Decoder.zeroValue(of: type, in: function) else {
          return .unsupported("zeroInitializer of \(type), whose zero bits the interpreter does not know as a value")
        }
        guard let address = i.arguments.first else {
          return .constant(dst: try slot(i), value: zero)
        }
        return .zeroMemory(dst: try slot(i), address: try slot(address), value: zero)
      default:
        break
      }
      // An LLVM intrinsic, so it has no builtin kind.
      if i.name.string == "int_trap" {
        try Decoder.checkOperandCount(of: i, 0)
        return .trap("trap")
      }
      if let op = floatBuiltinOp(i) {
        try Decoder.checkOperandCount(of: i, op.operandCount)
        return .floatBuiltin(dst: try slot(i), op: op, arguments: try slots(i.arguments))
      }
      guard let op = builtinOp(i) else {
        return .unsupported("builtin not implemented", category: .builtin)
      }
      if case .byteSwap = op {
        let width = i.type.canonicalType.builtinIntegerWidth
        if width % 16 != 0 {
          return .unsupported("int_bswap of \(width) bits, which LLVM allows only for a multiple of 16")
        }
      }
      try Decoder.checkOperandCount(of: i, op.operandCount)
      let operandTypes = i.arguments.map { $0.type }
      if op.takesOperandsOfOneType && operandTypes[1] != operandTypes[0] {
        return .unsupported("\(i.name.string) of \(operandTypes[0]) and \(operandTypes[1]) operands")
      }
      if let result = op.operandTypedResult(of: i.type), operandTypes[0] != result {
        return .unsupported("\(i.name.string) of a \(operandTypes[0]) operand for a \(result) result")
      }
      return .builtin(dst: try slot(i), op: op, arguments: try slots(i.arguments))
    case let i as BeginAccessInst:
      if checkedAccesses.contains(ObjectIdentifier(i)) {
        // IRGen asks the runtime for a modify access for every kind but
        // read. [init] and [deinit] must be static (IRGen rejects them
        // dynamic), so only unverified SIL checks them, and they modify.
        return .beginAccess(dst: try slot(i), source: try slot(i.operand.value), modify: i.accessKind != .read,
                            tracked: !i.hasNoNestedConflict)
      }
      return .forward(dst: try slot(i), source: try slot(i.operand.value))
    case let i as EndAccessInst:
      // Unverified SIL can end an access no begin_access began.
      guard let access = i.operand.value as? BeginAccessInst else {
        throw DecodeError(message: "end_access of a value no begin_access made")
      }
      if checkedAccesses.contains(ObjectIdentifier(access)) {
        return .endAccess(access: try slot(access))
      }
      return .nop
    case let i as UncheckedAddrCastInst:
      return .addressCast(dst: try slot(i), source: try slot(i.fromAddress),
                          from: i.fromAddress.type.canonicalType, to: i.type.canonicalType)
    case let i as AddressToPointerInst:
      return .addressToPointer(dst: try slot(i), address: try slot(i.address), type: i.address.type.canonicalType)
    case let i as PointerToAddressInst:
      return .pointerToAddress(dst: try slot(i), pointer: try slot(i.pointer), type: i.type.canonicalType)
    case let i as UncheckedTrivialBitCastInst:
      return try bitCast(i)
    case let i as UncheckedBitwiseCastInst:
      return try bitCast(i)
    case let i as UncheckedValueCastInst:
      return try bitCast(i)
    case is CopyValueInst, is ExplicitCopyValueInst, is BeginBorrowInst, is BorrowedFromInst, is MoveValueInst,
         is DropDeinitInst,
         is InitExistentialMetatypeInst,
         is ThinToThickFunctionInst, is ConvertFunctionInst, is ConvertEscapeToNoEscapeInst,
         is MarkDependenceInst,
         is UncheckedOwnershipInst, is UncheckedOwnershipConversionInst:
      guard let i = inst as? SingleValueInstruction else {
        // stop-coverage: unreachable: every instruction kind of this case is a SingleValueInstruction
        throw DecodeError(message: "forwarding instruction without a result")
      }
      return .forward(dst: try slot(i), source: try slot(i.operands[0].value))

    // Memory
    case let i as AllocStackInst:
      return .allocStack(dst: try slot(i), cxxCheck: cxxCheck(i.type))
    case let i as DeallocStackInst:
      return .deallocStack(address: try slot(i.operand.value))
    case let i as AllocGlobalInst:
      return .allocGlobal(i.global, cxxCheck: cxxCheck(i.global.type))
    case let i as GlobalAddrInst:
      return .globalAddr(dst: try slot(i), global: i.global, onceToken: Decoder.isOnceToken(i))
    case let i as StructElementAddrInst:
      guard let function else { return nil }
      guard let count = i.operand.value.type.getNominalFields(in: function)?.count else {
        // A resilient struct, or one with storage Swift cannot name, such as
        // a C struct with a bit-field.
        return .unsupported("struct_element_addr of \(i.operand.value.type), whose fields are not known")
      }
      return .project(dst: try slot(i), base: try slot(i.operand.value), component: .field(i.fieldIndex, count: count))
    case let i as TupleElementAddrInst:
      let count = i.operand.value.type.tupleElements.count
      return .project(dst: try slot(i), base: try slot(i.operand.value), component: .field(i.fieldIndex, count: count))
    case let i as InitEnumDataAddrInst:
      return .project(dst: try slot(i), base: try slot(i.operand.value), component: .payload(case: i.caseIndex))
    case let i as UncheckedEnumDataAddrInstBase:
      // unchecked_take_enum_data_addr and unchecked_inplace_enum_data_addr:
      // the payload's address; reading through it checks the case.
      return .project(dst: try slot(i), base: try slot(i.enum), component: .payload(case: i.caseIndex))
    case let i as InjectEnumAddrInst:
      return .injectEnum(address: try slot(i.operand.value), caseIndex: i.caseIndex)
    case let i as LoadInst:
      return .load(dst: try slot(i), address: try slot(i.address), take: i.loadOwnership == .take)
    case let i as LoadBorrowInst:
      return .load(dst: try slot(i), address: try slot(i.address), take: false)
    case let i as StoreInst:
      return .store(source: try slot(i.sourceOperand.value), address: try slot(i.destinationOperand.value),
                    destroyed: i.storeOwnership == .assign ? Decoder.deinitCheck(i.source.type) : nil)
    case let i as StoreBorrowInst:
      return .storeBorrow(dst: try slot(i), source: try slot(i.sourceOperand.value),
                          address: try slot(i.destinationOperand.value))
    case let i as CopyAddrInst:
      return try copyAddr(i)
    case let i as ExplicitCopyAddrInst:
      // Swift's `copy x` of an address-only value, which copies as copy_addr does.
      return try copyAddr(i)
    case let i as DestroyAddrInst:
      return .destroyAddr(address: try slot(i.operand.value), destroyed: Decoder.deinitCheck(i.operand.value.type))
    case let i as DestroyValueInst:
      // A dead-end destroy, on a path to `unreachable`, destroys nothing.
      guard !i.isDeadEnd, let type = Decoder.deinitCheck(i.operand.value.type) else { return .nop }
      // Of a drop_deinit result, the type's own deinit does not run, and
      // its fields' do.
      return .destroyValue(source: try slot(i.operand.value), type: type,
                           ownDeinitDropped: Decoder.isDropDeinitResult(i.operand.value))

    // Calls and control flow
    case let i as CondFailInst:
      return .condFail(condition: try slot(i.condition), message: i.message.string)
    case let i as ApplyInst:
      return .apply(dst: try slot(i), callee: try slot(i.callee), arguments: try slots(i.arguments),
                    site: i, substitutions: i.substitutionMap)
    case let i as TryApplyInst:
      return .tryApply(callee: try slot(i.callee), arguments: try slots(i.arguments), site: i,
                       substitutions: i.substitutionMap, normal: index(of: i.normalBlock),
                       error: index(of: i.errorBlock))
    case let i as PartialApplyInst:
      let captures = try ownedCaptures(of: i)
      return .partialApply(dst: try slot(i), callee: try slot(i.callee), arguments: try slots(i.arguments),
                           site: i, substitutions: i.substitutionMap, owned: captures.owned,
                           defersOwned: i.isOnStack && i.isNoncopyable, moved: captures.moved)
    case let i as BeginApplyInst:
      if i.isCalleeAllocated {
        return .unsupported("begin_apply of a coroutine that allocates its own frame (yield_once_2)")
      }
      return .beginApply(yields: try slots(i.yieldedValues), token: try slot(i.token), callee: try slot(i.callee),
                         arguments: try slots(i.arguments), site: i, substitutions: i.substitutionMap)
    case let i as EndApplyInst:
      return .endApply(dst: try slot(i), token: try slot(i.operand.value))
    case let i as AbortApplyInst:
      return .abortApply(token: try slot(i.operand.value))
    case let i as YieldInst:
      return .yield(values: try slots(i.operands.values), resume: index(of: i.resumeBlock),
                    unwind: index(of: i.unwindBlock))
    case is UnwindInst:
      return .unwind
    case let i as BranchInst:
      return .branch(try edge(i.targetBlock, i.operands.values))
    case let i as CondBranchInst:
      // A cond_br's only operand is its condition; it passes no arguments.
      guard i.trueBlock.arguments.isEmpty && i.falseBlock.arguments.isEmpty else {
        throw DecodeError(message: "cond_br to a block with arguments")
      }
      return .condBranch(condition: try slot(i.condition),
                         onTrue: Edge(block: index(of: i.trueBlock), arguments: []),
                         onFalse: Edge(block: index(of: i.falseBlock), arguments: []))
    case let i as SwitchEnumInstBase:
      var cases: [Int: Int] = [:]
      for (caseIndex, block) in i.cases {
        cases[caseIndex] = index(of: block)
      }
      let defaultSuccessor = i.getSuccessorForDefault()
      let defaultBlock = defaultSuccessor.map { index(of: $0) }
      if i is SwitchEnumAddrInst {
        return .switchEnumAddr(address: try slot(i.enumOp), cases: cases, defaultBlock: defaultBlock)
      }
      // The verifier checks the types the destinations take; without it
      // (-sil-verify-none) a payload could reach an argument of another type.
      if let function {
        for (caseIndex, block) in i.cases where !block.arguments.isEmpty {
          let payload = i.enumOp.type.getEnumCasePayload(of: caseIndex, in: function)
          if block.arguments.count != 1 || block.arguments[0].type != payload {
            let taken = block.arguments.map { "\($0.type)" }.joined(separator: ", ")
            throw DecodeError(message: "switch_enum destination for case \(caseIndex) takes (\(taken)), not its payload")
          }
        }
      }
      var defaultTakesPayload = false
      if let block = defaultSuccessor, !block.arguments.isEmpty {
        // The verifier allows the enum itself, or the unique remaining
        // case's payload. (A remaining case without a payload stops where
        // the run takes it.)
        let argument = block.arguments[0].type
        let unique = i.getUniqueCaseForDefault()
        let payload = unique.flatMap { caseIndex in function.flatMap { i.enumOp.type.getEnumCasePayload(of: caseIndex, in: $0) } }
        guard block.arguments.count == 1,
              argument == i.enumOp.type || (unique != nil && (payload == nil || payload == argument)) else {
          let taken = block.arguments.map { "\($0.type)" }.joined(separator: ", ")
          throw DecodeError(message: "switch_enum default destination takes (\(taken)), not the enum or the remaining case's payload")
        }
        defaultTakesPayload = argument != i.enumOp.type
      }
      return .switchEnum(source: try slot(i.enumOp), cases: cases, defaultBlock: defaultBlock,
                         defaultTakesPayload: defaultTakesPayload)
    case let i as ReturnInst:
      return .return(try slot(i.returnedValue))
    case let i as ThrowInst:
      return .throw(try slot(i.thrownValue))
    case is ThrowAddrInst:
      return .throw(nil)
    case is UnreachableInst:
      return .unreachable
    case is DebugValueInst, is DebugStepInst, is EndBorrowInst,
         is EndLifetimeInst, is FixLifetimeInst, is ExtendLifetimeInst,
         is MarkDependenceAddrInst:
      return .nop
    default:
      return nil
    }
  }

  /// The literal's value if it fits in 64 bits. A `Builtin.IntLiteral` gets
  /// width 0 and is sign-extended from its own bit width.
  static func integerValue(_ i: IntegerLiteralInst) -> IntValue? {
    let width = i.type.canonicalType.builtinIntegerWidth
    let bitWidth = i.bitWidth
    if bitWidth > 64 { return nil }
    let word = i.word(at: 0)
    if width > 0 {
      return IntValue(bits: word, width: width)
    }
    return IntValue(signed: IntValue(bits: word, width: bitWidth).signed, width: 0)
  }

  /// Why the engine cannot model a builtin's operands or result, or nil.
  /// Integers are modeled up to 64 bits and floating point at 32 and 64
  /// bits; a builtin on anything wider, such as `Int128` or `Float80`
  /// arithmetic, stops the run instead of computing a wrong value.
  static func unmodeledType(of i: BuiltinInst) -> String? {
    var types: [CanonicalType] = i.arguments.map { $0.type.canonicalType }
    let result = i.type.canonicalType
    types.append(result)
    if result.isTuple {
      types += i.type.tupleElements.map { $0.canonicalType }
    }
    return types.lazy.compactMap(unmodeledWidth(of:)).first
  }

  /// Why the engine cannot model a value of `type`, a builtin integer or
  /// floating-point type, or nil: integers are modeled up to 64 bits and
  /// floating point at 32 and 64 bits.
  static func unmodeledWidth(of type: CanonicalType) -> String? {
    let intWidth = type.builtinIntegerWidth
    if intWidth > 64 {
      return "\(intWidth)-bit integers"
    }
    let floatWidth = type.builtinFloatWidth
    if floatWidth != 0 && floatWidth != 32 && floatWidth != 64 {
      return "\(floatWidth)-bit floating point"
    }
    return nil
  }

  /// The floating-point builtins, including the LLVM intrinsics that the
  /// standard library calls by name (`int_round_FPIEEE64` and the like).
  private func floatBuiltinOp(_ i: BuiltinInst) -> FloatBuiltinOp? {
    let resultFloatWidth = i.type.canonicalType.builtinFloatWidth
    let resultIntWidth = i.type.canonicalType.builtinIntegerWidth
    let firstArgumentIsFloat = i.arguments.first?.type.canonicalType.isBuiltinFloat ?? false
    switch i.id {
    case .FAdd: return .binary(.add)
    case .FSub: return .binary(.sub)
    case .FMul: return .binary(.mul)
    case .FDiv: return .binary(.div)
    case .FRem: return .binary(.rem)
    case .FNeg: return .negate
    case .FCMP_OEQ: return .compare(.oeq)
    case .FCMP_OGT: return .compare(.ogt)
    case .FCMP_OGE: return .compare(.oge)
    case .FCMP_OLT: return .compare(.olt)
    case .FCMP_OLE: return .compare(.ole)
    case .FCMP_ONE: return .compare(.one)
    case .FCMP_ORD: return .compare(.ord)
    case .FCMP_UEQ: return .compare(.ueq)
    case .FCMP_UGT: return .compare(.ugt)
    case .FCMP_UGE: return .compare(.uge)
    case .FCMP_ULT: return .compare(.ult)
    case .FCMP_ULE: return .compare(.ule)
    case .FCMP_UNE: return .compare(.une)
    case .FCMP_UNO: return .compare(.uno)
    case .SIToFP: return resultFloatWidth > 0 ? .fromInteger(signed: true, width: resultFloatWidth) : nil
    case .UIToFP: return resultFloatWidth > 0 ? .fromInteger(signed: false, width: resultFloatWidth) : nil
    case .FPToSI: return resultIntWidth > 0 ? .toInteger(signed: true, width: resultIntWidth) : nil
    case .FPToUI: return resultIntWidth > 0 ? .toInteger(signed: false, width: resultIntWidth) : nil
    case .FPExt, .FPTrunc: return resultFloatWidth > 0 ? .resize(width: resultFloatWidth) : nil
    case .BitCast:
      if firstArgumentIsFloat && resultIntWidth > 0 { return .bitsToInteger(width: resultIntWidth) }
      if !firstArgumentIsFloat && resultFloatWidth > 0 { return .bitsToFloat(width: resultFloatWidth) }
      return nil
    default:
      break
    }
    guard firstArgumentIsFloat, resultFloatWidth > 0 else { return nil }
    let name = i.name.string
    for (prefix, rounding) in [("int_round_", FloatBuiltinOp.Rounding.round), ("int_rint_", .rint),
                               ("int_trunc_", .trunc), ("int_ceil_", .ceil), ("int_floor_", .floor)] {
      if name.hasPrefix(prefix) { return .rounding(rounding) }
    }
    if name.hasPrefix("int_fabs_") { return .absoluteValue }
    if name.hasPrefix("int_sqrt_") { return .squareRoot }
    return nil
  }

  /// Whether `globalAddr` is the address of a lazy global's once token: a
  /// `Builtin.Word` global whose address `address_to_pointer` turns into
  /// the token of a `builtin "once"` or `"onceWithContext"`, as a lazy
  /// global's addressor does. Only a token starts as zero without an
  /// `alloc_global`; any other global read before one stops.
  private static func isOnceToken(_ globalAddr: GlobalAddrInst) -> Bool {
    guard globalAddr.global.type.canonicalType.isBuiltinWord else { return false }
    return globalAddr.uses.users(ofType: AddressToPointerInst.self).contains { pointer in
      pointer.uses.contains { use in
        use.index == 0 && (use.instruction as? BuiltinInst).map { $0.id == .Once || $0.id == .OnceWithContext } == true
      }
    }
  }

  /// The SIL parser and verifier accept a builtin with any number of
  /// operands, and the interpreter's builtins read the ones they take.
  private static func checkOperandCount(of i: BuiltinInst, _ count: Int) throws {
    let n = i.arguments.count
    guard n == count else {
      throw DecodeError(message: "builtin with \(n) operand\(n == 1 ? "" : "s"), which takes \(count)")
    }
  }

  /// The type a destroy of a `type` value checks for deinits, or nil if it
  /// has none to check: a noncopyable type, since only a noncopyable struct
  /// or enum can have a deinit or hold one that has, and the interpreter has
  /// no classes yet. That includes a noncopyable closure (`@callable(once)`
  /// or `@once`),
  /// whose destroy reports an on-stack context's pending release
  /// (`PendingRelease`); what an escaping closure's context owns is checked
  /// where the closure is made (`ownedCaptures(of:)`). The type is the
  /// operand's, in the function's generic context, so a generic
  /// `T: ~Copyable` gets the check and the engine decides it for the type
  /// that `T` stands for.
  private static func deinitCheck(_ type: SIL.`Type`) -> DeinitCheck? {
    guard type.isMoveOnly else {
      return nil
    }
    return type.hasArchetype ? .generic(type.canonicalType) : .concrete(type.objectType)
  }

  /// Of the captures that the context of the closure `i` makes owns
  /// (`contextOwns`): `owned`, those that may run a deinit when the context
  /// is released, values of a noncopyable type or of a generic
  /// `T: ~Copyable`; and `moved`, the indices of the addresses, whose
  /// values `partial_apply` takes into the context.
  private func ownedCaptures(of i: PartialApplyInst) throws -> (owned: [OwnedCapture], moved: [Int]) {
    var owned: [OwnedCapture] = []
    var moved: [Int] = []
    for (index, operand) in i.argumentOperands.enumerated() where Decoder.contextOwns(operand, of: i) {
      let isAddress = operand.value.type.isAddress
      if isAddress {
        moved.append(index)
      }
      if let type = Decoder.deinitCheck(operand.value.type) {
        owned.append(OwnedCapture(slot: try slot(operand.value), type: type, isAddress: isAddress))
      }
    }
    return (owned, moved)
  }

  /// Whether the context of the closure `i` makes owns the argument of
  /// `operand`, as the compiler decides. For a value, `partial_apply`
  /// consumes what the context owns (`OperandOwnership.cpp`: every
  /// non-trivial value of an escaping closure, and of an on-stack one only
  /// what a noncopyable closure's callee consumes, `contextBorrowsArgument`);
  /// a trivial value has no ownership, and no deinit. For an address, the
  /// capture's convention decides (`PartialApplyInst.captureConvention(of:)`):
  /// an escaping closure owns every address but an `inout` one, and an
  /// on-stack one only a noncopyable closure's noncopyable `@in` address;
  /// `partial_apply` takes the value and leaves the memory uninitialized.
  private static func contextOwns(_ operand: Operand, of i: PartialApplyInst) -> Bool {
    guard operand.value.type.isAddress else {
      return operand.endsLifetime
    }
    return i.captureConvention(of: operand).isConsumed
  }

  /// Whether `value` is a `drop_deinit` result, through the ownership
  /// instructions that pass one on, as the verifier and the deinit
  /// devirtualizer find it (`lookThoughOwnershipInstructions`).
  private static func isDropDeinitResult(_ value: any Value) -> Bool {
    value.lookThoughOwnershipInstructions is DropDeinitInst
  }

  /// The value whose bits are all zero, as zeroInitializer makes it: an
  /// integer or float of zero, or a struct or tuple of those. nil for a type
  /// whose zero bits the interpreter has no value for: an enum, whose case
  /// the bits give by IRGen's encoding of its tag; a null pointer, reference,
  /// function, or metatype; a builtin it does not model, such as a vector;
  /// a resilient struct; or a generic type.
  static func zeroValue(of type: SIL.`Type`, in function: Function) -> InterpValue? {
    if let parts = type.partTypes(in: function) {
      var fields: [InterpValue] = []
      for part in parts {
        guard let zero = zeroValue(of: part, in: function) else {
          return nil
        }
        fields.append(zero)
      }
      return .aggregate(fields)
    }
    let leaf = type.canonicalType
    guard unmodeledWidth(of: leaf) == nil else {
      return nil
    }
    if leaf.builtinIntegerWidth > 0 {
      return .int(IntValue(bits: 0, width: leaf.builtinIntegerWidth))
    }
    if leaf.builtinFloatWidth > 0 {
      return .float(FloatValue(bits: 0, width: leaf.builtinFloatWidth))
    }
    return nil
  }

  /// Whether a value of `type`, a formal type, has `type` as its dynamic
  /// type, as swift_getDynamicType gives it: a struct, enum, tuple, or
  /// function, or the metatype of such a type (a metatype's dynamic type is
  /// the metatype of the type it holds). A class instance's is its dynamic
  /// class, which the interpreter has no instances to know yet (T5.1); an
  /// existential, a builtin type, or an archetype also answers false.
  static func isDynamicTypeStatic(_ type: CanonicalType) -> Bool {
    if type.isMetatype {
      return isDynamicTypeStatic(type.instanceTypeOfMetatype)
    }
    return type.isStruct || type.isEnum || type.isTuple || type.isFunction
  }

  /// The type an allocation of `type` checks for C++ values: a generic
  /// type, which the engine decides for the type it stands for, unless it
  /// is trivial, and so for any type it stands for; or one that holds a C++
  /// value (`cxxValue`); nil for any other.
  private func cxxCheck(_ type: SIL.`Type`) -> CanonicalType? {
    // A static initializer allocates nothing.
    guard let function else {
      return nil
    }
    if type.hasArchetype {
      return type.isTrivial(in: function) ? nil : type.canonicalType
    }
    return Decoder.cxxValue(in: type, function) != nil ? type.canonicalType : nil
  }

  /// The C++ type of a value that a value of `type` holds, and whose copies,
  /// moves, and destroys run C++ code (a special member that is not
  /// trivial, such as a destructor), which the interpreter does not run;
  /// nil if it holds none. Such a C++ type is the imported struct that Swift
  /// lowers as address-only, since the importer marks a record that cannot
  /// be passed in registers `isCxxNonTrivial` and type lowering makes that
  /// address-only. Any other imported type runs no C++ code here: a record
  /// whose special members are trivial, even a noncopyable one, a C struct
  /// with ARC fields, and a class, whose references the interpreter does not
  /// copy into existence.
  static func cxxValue(in type: SIL.`Type`, _ function: Function) -> CanonicalType? {
    if type.isTrivial(in: function) {
      return nil
    }
    if let nominal = type.nominal, nominal.hasClangNode {
      return type.isStruct && !type.isLoadable(in: function) ? type.canonicalType : nil
    }
    let parts = type.partTypes(in: function) ?? type.getEnumCases(in: function)?.compactMap(\.payload) ?? []
    return parts.lazy.compactMap { cxxValue(in: $0, function) }.first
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
    case .AssumeNonNegative: return resultWidth > 0 ? .assumeNonNegative : nil
    default:
      // An LLVM intrinsic has no builtin kind, so it is matched by name,
      // which ends with its type: `int_ctpop_Int16`.
      guard resultWidth > 0 else { return nil }
      let name = i.name.string
      for (prefix, op) in [("int_ctpop_", BuiltinOp.bitCount(.population)), ("int_ctlz_", .bitCount(.leadingZeros)),
                           ("int_cttz_", .bitCount(.trailingZeros)), ("int_bswap_", .byteSwap)] {
        if name.hasPrefix(prefix) { return op }
      }
      return nil
    }
  }
}

extension SIL.`Type` {
  /// The types of a tuple's elements or a struct's fields; nil for another
  /// type, or a resilient struct, whose fields are not all known.
  func partTypes(in function: Function) -> [SIL.`Type`]? {
    if isTuple {
      return Array(tupleElements)
    }
    return isStruct ? getNominalFields(in: function).map(Array.init) : nil
  }
}

/// How a bit cast builds its result from its operand's leaves: integers,
/// floats, and values of any other type that is not a struct or tuple.
///
/// The interpreter has values, not bytes, so a bit cast is done leaf for
/// leaf, and only where the two layouts put the same leaves at the same
/// offsets. Swift lays out a struct and a tuple alike, each field at the
/// next offset its alignment allows, so two layouts agree when their trees
/// do, compared without the structs and tuples of one part (a part's
/// layout is its own) and of none (they move nothing). The leaves must have
/// the same width, read as each other's kind (an integer and a float of a
/// width are the same bits), or be of the same type. A result smaller than
/// its operand, which the cast allows, matches the operand's first parts
/// whole, or a part of its first part, at offset 0: a match inside a later
/// part could move it.
indirect enum BitCast {
  /// A struct or tuple of the parts, in order.
  case aggregate([BitCast])
  /// The operand's leaf at `path` (the field indices from the operand
  /// down), read as a leaf of `type`.
  case leaf(path: [Int], read: Read, type: CanonicalType)

  enum Read {
    /// The value itself: the same type, or integers of the same width.
    case same
    /// An integer's bits as a float of their width.
    case asFloat(width: Int)
    /// A float's bits as an integer of their width.
    case asInteger(width: Int)
  }

  /// A layout's tree: a leaf, with its type and path, or a struct or tuple
  /// of other than one part.
  private indirect enum Shape {
    case leaf(CanonicalType, path: [Int])
    case parts([Shape])
  }

  /// How to build a `type` from a `from`, or nil if the layouts do not
  /// match leaf for leaf, either holds a resilient struct, or either is
  /// generic.
  static func result(_ type: SIL.`Type`, from: SIL.`Type`, in function: Function) -> BitCast? {
    if type.hasArchetype || from.hasArchetype {
      return nil
    }
    guard let resultShape = shape(of: type, path: [], in: function),
          let operandShape = shape(of: from, path: [], in: function),
          let reads = match(resultShape, operandShape) else {
      return nil
    }
    let byPath = Dictionary(uniqueKeysWithValues: reads.map { ($0.result, ($0.operand, $0.read)) })
    return build(type, path: [], from: byPath, in: function)
  }

  private static func shape(of type: SIL.`Type`, path: [Int], in function: Function) -> Shape? {
    guard takesApart(type) else {
      let leaf = type.canonicalType
      if Decoder.unmodeledWidth(of: leaf) != nil {
        return nil
      }
      return .leaf(leaf, path: path)
    }
    guard let partTypes = type.partTypes(in: function) else {
      return nil
    }
    var parts: [Shape] = []
    for (index, part) in partTypes.enumerated() {
      guard let partShape = shape(of: part, path: path + [index], in: function) else {
        return nil
      }
      if case .parts(let inner) = partShape, inner.isEmpty {
        continue
      }
      parts.append(partShape)
    }
    return parts.count == 1 ? parts[0] : .parts(parts)
  }

  private typealias LeafRead = (result: [Int], operand: [Int], read: Read)

  /// The reads that give `result` from `operand`, which may be larger.
  private static func match(_ result: Shape, _ operand: Shape) -> [LeafRead]? {
    if case .parts(let resultParts) = result, resultParts.isEmpty {
      return []
    }
    if let reads = matchWhole(result, operand) {
      return reads
    }
    guard case .parts(let operandParts) = operand, let first = operandParts.first else {
      return nil
    }
    if case .parts(let resultParts) = result, resultParts.count < operandParts.count,
       let reads = matchEach(resultParts, operandParts.prefix(resultParts.count)) {
      return reads
    }
    return match(result, first)
  }

  /// The reads when the two layouts are the same.
  private static func matchWhole(_ result: Shape, _ operand: Shape) -> [LeafRead]? {
    switch (result, operand) {
    case (.leaf(let resultType, let resultPath), .leaf(let operandType, let operandPath)):
      return read(resultType, from: operandType).map { [(resultPath, operandPath, $0)] }
    case (.parts(let resultParts), .parts(let operandParts)) where resultParts.count == operandParts.count:
      return matchEach(resultParts, operandParts[...])
    default:
      return nil
    }
  }

  private static func matchEach(_ results: [Shape], _ operands: ArraySlice<Shape>) -> [LeafRead]? {
    var reads: [LeafRead] = []
    for (result, operand) in zip(results, operands) {
      guard let partReads = matchWhole(result, operand) else {
        return nil
      }
      reads += partReads
    }
    return reads
  }

  private static func read(_ type: CanonicalType, from operand: CanonicalType) -> Read? {
    if type == operand {
      return .same
    }
    let (intWidth, floatWidth) = (type.builtinIntegerWidth, type.builtinFloatWidth)
    let (operandIntWidth, operandFloatWidth) = (operand.builtinIntegerWidth, operand.builtinFloatWidth)
    if operandIntWidth > 0 && operandIntWidth == intWidth {
      return .same
    }
    if operandIntWidth > 0 && operandIntWidth == floatWidth {
      return .asFloat(width: floatWidth)
    }
    if operandFloatWidth > 0 && operandFloatWidth == intWidth {
      return .asInteger(width: intWidth)
    }
    return nil
  }

  /// Whether a layout is matched part by part: a tuple's, or a Swift
  /// struct's. An imported C struct keeps Clang's layout, which a packed or
  /// over-aligned one does not lay out as Swift lays out a tuple, so it is a
  /// leaf, which only the same type matches.
  private static func takesApart(_ type: SIL.`Type`) -> Bool {
    type.isTuple || (type.isStruct && type.nominal?.hasClangNode != true)
  }

  /// The result's tree, as its type has it, its leaves read from `reads`.
  private static func build(_ type: SIL.`Type`, path: [Int], from reads: [[Int]: ([Int], Read)],
                            in function: Function) -> BitCast? {
    guard takesApart(type) else {
      return reads[path].map { .leaf(path: $0.0, read: $0.1, type: type.canonicalType) }
    }
    guard let partTypes = type.partTypes(in: function) else {
      return nil
    }
    var parts: [BitCast] = []
    for (index, part) in partTypes.enumerated() {
      guard let built = build(part, path: path + [index], from: reads, in: function) else {
        return nil
      }
      parts.append(built)
    }
    return .aggregate(parts)
  }
}
