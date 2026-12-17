//===--- Engine.swift - The SIL interpreter's machine ---------------------===//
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
public import SIL

/// One activation of an interpreted function. Frames live on the engine's
/// own stack, so interpreted recursion never grows the host stack.
final class Frame {
  /// What happens when this frame returns, yields, or unwinds.
  enum Continuation {
    /// The outermost frame: its return value ends the run.
    case entry
    /// A call: the return value goes to the caller's `resultSlot`, and the
    /// caller resumes after the call.
    case call(resultSlot: Slot)
    /// A `try_apply`: a return continues the caller at its `normal` block, a
    /// throw at its `error` block, each with the value as block argument.
    case tryCall(normal: Int, error: Int)
    /// A coroutine started by `begin_apply`: its first `yield` writes the
    /// caller's yield slots and token, and the caller resumes.
    case coroutineStart(yieldSlots: [Slot], tokenSlot: Slot)
    /// A coroutine resumed by `end_apply`: its return value goes to the
    /// caller's `resultSlot`.
    case coroutineResumed(resultSlot: Slot)
    /// A coroutine unwound by `abort_apply`: it ends with `unwind`.
    case coroutineAborted
  }

  let code: DecodedFunction
  var slots: [InterpValue]
  var block = 0
  var index = 0
  /// Replacements for the function's generic parameters in this activation.
  let substitutions: SubstitutionMap
  var continuation: Continuation
  /// Whether the trace has its full level in this frame
  /// (`TraceOptions.functions`).
  var traced = true

  init(code: DecodedFunction, arguments: [InterpValue], substitutions: SubstitutionMap,
       continuation: Continuation) {
    self.code = code
    self.slots = Array(repeating: .uninitialized, count: code.slotCount)
    self.substitutions = substitutions
    self.continuation = continuation
    for (slot, value) in zip(code.blockArguments[0], arguments) {
      slots[slot] = value
    }
  }

  var currentInstruction: Instruction { code.instructions[block][index] }

  /// `type`, which may mention the function's archetypes, in this activation.
  func substitute(_ type: CanonicalType) -> CanonicalType {
    substitutions.isEmpty ? type : type.subst(with: substitutions)
  }
}

/// Why execution stops early, as thrown inside the engine. The frames are
/// not part of it: `Engine.run` reads them from the frame stack where it
/// catches the error, which is the stack the error was thrown from.
struct Trap: Error {
  /// True for a trap of the program itself (`cond_fail`, `unreachable`, a
  /// fatal error, undefined behaviour in a builtin); false when the program
  /// does something the interpreter cannot interpret yet.
  let isProgramTrap: Bool
  let message: String
}

/// One frame of a stop's backtrace: the function and the instruction it was
/// executing (for a caller, the call).
public struct StopFrame {
  public let function: Function
  public let instruction: Instruction
}

/// Why a run stopped before the function returned.
public struct Stop {
  /// True for a trap of the program itself; false when the program does
  /// something the interpreter cannot interpret yet, or a limit is reached.
  public let isProgramTrap: Bool
  public let message: String
  /// Innermost frame first.
  public let backtrace: [StopFrame]
}

/// The result of interpreting a function.
public enum Outcome {
  /// The function returned. `integer` is the value as a signed integer, if
  /// it is one or a struct around one (`Int32`); `description` is the value
  /// as text.
  case returned(integer: Int?, description: String)
  case stopped(Stop)
}

/// Limits that stop a run which would not end, with a backtrace.
struct Limits {
  /// Terminators plus calls, as rustc counts terminators.
  var steps = 100_000_000
  var frames = 10_000
}

/// Interprets SIL functions. A function without a body is answered by the
/// shims (`Shims.swift`), or deserialized from its module; if neither
/// works, the call stops the run.
public struct Engine {
  private let host: any InterpreterHost
  private var decoded: [Function: DecodedFunction] = [:]
  private var frames: [Frame] = []
  private var globals: [GlobalVariable: MemoryBlock] = [:]
  private var steps = 0
  private let limits: Limits
  private let assertConfiguration: Int
  private var tracer: Tracer
  private var blockCount = 0
  /// Bytes the program wrote through `putchar`.
  public private(set) var output: [UInt8] = []

  /// `assertConfiguration` is the value of the `assert_configuration`
  /// builtin: 0 for debug, 1 for release, 2 for unchecked.
  public init(host: any InterpreterHost, assertConfiguration: Int, trace: TraceOptions = TraceOptions()) {
    self.host = host
    self.limits = Limits()
    self.assertConfiguration = assertConfiguration
    self.tracer = Tracer(trace)
  }

  /// The events before the run stopped, oldest first, as trace lines
  /// (`TraceOptions.recentEvents` of them at most).
  public func recentEvents() -> [String] {
    tracer.recentLines()
  }

  /// Interprets `function`. Its arguments are values the interpreter cannot
  /// look into, one per description: the program may pass them on, but any
  /// other use stops the run.
  public mutating func run(_ function: Function, opaqueArguments: [String]) -> Outcome {
    do {
      try push(function, arguments: opaqueArguments.map { .opaque($0) },
               substitutions: SubstitutionMap(), continuation: .entry)
      let value = try loop()
      return .returned(integer: value.unwrappedInt.map { Int($0.signed) }, description: value.description)
    } catch let trap as Trap {
      return .stopped(stop(trap))
    } catch let error as MemoryError {
      return .stopped(stop(limitation(error.message)))
    } catch {
      return .stopped(stop(limitation("\(error)")))
    }
  }

  private func stop(_ trap: Trap) -> Stop {
    Stop(isProgramTrap: trap.isProgramTrap, message: trap.message,
         backtrace: frames.reversed().map {
           StopFrame(function: $0.code.function, instruction: $0.currentInstruction)
         })
  }

  // MARK: - The loop

  private mutating func loop() throws -> InterpValue {
    while let frame = frames.last {
      let op = frame.code.code[frame.block][frame.index]
      let tracingInsts = tracer.level >= .insts && level(in: frame) >= .insts
      if tracingInsts {
        flushMemoryEvents()
        if op.leavesInstruction {
          emit(Engine.text(of: frame.currentInstruction), depth: frames.count - 1)
        }
      }
      switch op {
      // Values
      case .integerLiteral(let dst, let value):
        frame.slots[dst] = .int(value)
      case .floatLiteral(let dst, let value):
        frame.slots[dst] = .float(value)
      case .stringLiteral(let dst, let bytes):
        let block = newBlock(.bytes(bytes), kind: "string literal")
        traceMemory("alloc #\(block.id) string literal \(Tracer.format(block.value))", in: frame)
        frame.slots[dst] = .rawPointer(Pointer(address: Address(block), byteOffset: 0))
      case .functionRef(let dst, let function):
        frame.slots[dst] = .function(function)
      case .aggregate(let dst, let fields):
        frame.slots[dst] = .aggregate(fields.map { frame.slots[$0] })
      case .extract(let dst, let source, let field):
        guard case .aggregate(let fields) = frame.slots[source], field < fields.count else {
          throw limitation("extract of field \(field) from \(frame.slots[source])")
        }
        frame.slots[dst] = fields[field]
      case .enumValue(let dst, let caseIndex, let payload):
        frame.slots[dst] = .enumCase(caseIndex, payload.map { frame.slots[$0] })
      case .uncheckedEnumData(let dst, let source, let caseIndex):
        guard case .enumCase(caseIndex, let payload?) = frame.slots[source] else {
          throw limitation("payload of case \(caseIndex) taken from \(frame.slots[source])")
        }
        frame.slots[dst] = payload
      case .selectEnum(let dst, let source, let cases, let defaultResult):
        guard case .enumCase(let caseIndex, _) = frame.slots[source] else {
          throw limitation("select_enum on \(frame.slots[source])")
        }
        guard let result = cases[caseIndex] ?? defaultResult else {
          throw limitation("select_enum has no result for case \(caseIndex)")
        }
        frame.slots[dst] = frame.slots[result]
      case .metatype(let dst, let type):
        frame.slots[dst] = .metatype(frame.substitute(type))
      case .witnessMethod(let dst, let conformance, let member):
        frame.slots[dst] = try witness(of: member, in: conformance, frame)
      case .builtin(let dst, let builtin, let arguments):
        frame.slots[dst] = try evaluate(builtin, arguments.map { frame.slots[$0] })
      case .floatBuiltin(let dst, let builtin, let arguments):
        do {
          frame.slots[dst] = try Floats.evaluate(builtin, arguments.map { frame.slots[$0] })
        } catch let error as BuiltinError {
          throw programTrap(error.message)
        }
      case .enumTag(let dst, let source):
        var value = frame.slots[source]
        if case .address(let a) = value { value = try Memory.read(a) }
        guard case .enumCase(let caseIndex, _) = value else {
          throw limitation("getEnumTag of \(value)")
        }
        frame.slots[dst] = .int(IntValue(bits: UInt64(caseIndex), width: 32))
      case .layout(let dst, let query, let type):
        let concrete = frame.substitute(type)
        let lowered = concrete.loweredType(in: frame.code.function)
        guard let value = host.layout(query, of: lowered) else {
          throw limitation("the layout of \(concrete.printedName) is not known statically")
        }
        frame.slots[dst] = .int(IntValue(bits: UInt64(value), width: 64))
      case .forward(let dst, let source):
        frame.slots[dst] = frame.slots[source]

      // Memory
      case .allocStack(let dst):
        let block = newBlock(kind: "stack allocation")
        traceMemory("alloc #\(block.id) stack", in: frame)
        frame.slots[dst] = .address(Address(block))
      case .deallocStack(let address):
        // An on-stack closure (partial_apply [on_stack]) is deallocated too;
        // it holds no interpreter memory.
        if case .address(let a) = frame.slots[address] {
          a.block.isLive = false
          traceMemory("dealloc #\(a.block.id)", in: frame)
        }
      case .allocGlobal(let global):
        let block = newBlock(kind: "global @\(global.name)")
        traceMemory("alloc #\(block.id) global @\(global.name)", in: frame)
        globals[global] = block
      case .globalAddr(let dst, let global):
        frame.slots[dst] = .address(Address(try storage(of: global)))
      case .project(let dst, let base, let component):
        frame.slots[dst] = .address(try toAddress(frame.slots[base]).appending(component))
      case .load(let dst, let address, let take):
        let a = try toAddress(frame.slots[address])
        frame.slots[dst] = try Memory.read(a)
        traceMemory("read \(Tracer.format(a)) = \(Tracer.format(frame.slots[dst]))", in: frame)
        if take {
          try Memory.write(a, .uninitialized)
          traceMemory("take \(Tracer.format(a))", in: frame)
        }
      case .store(let source, let address):
        let a = try toAddress(frame.slots[address])
        try Memory.write(a, frame.slots[source])
        traceMemory("write \(Tracer.format(a)) = \(Tracer.format(frame.slots[source]))", in: frame)
      case .copyAddr(let source, let destination, let take):
        let from = try toAddress(frame.slots[source])
        let to = try toAddress(frame.slots[destination])
        let value = try Memory.read(from)
        try Memory.write(to, value)
        traceMemory("read \(Tracer.format(from)) = \(Tracer.format(value))", in: frame)
        traceMemory("write \(Tracer.format(to)) = \(Tracer.format(value))", in: frame)
        if take {
          try Memory.write(from, .uninitialized)
          traceMemory("take \(Tracer.format(from))", in: frame)
        }
      case .destroyAddr(let address):
        let a = try toAddress(frame.slots[address])
        try Memory.write(a, .uninitialized)
        traceMemory("destroy \(Tracer.format(a))", in: frame)
      case .injectEnum(let address, let caseIndex):
        // init_enum_data_addr may already have selected the case and written
        // its payload; otherwise this is a case without a payload.
        let a = try toAddress(frame.slots[address])
        if case .enumCase(caseIndex, _)? = try? Memory.read(a) {
        } else {
          try Memory.write(a, .enumCase(caseIndex, nil))
          traceMemory("write \(Tracer.format(a)) = case \(caseIndex)", in: frame)
        }

      // Calls and control flow
      case .condFail(let condition, let message):
        if try integer(frame.slots[condition]).isTrue {
          throw programTrap(message.isEmpty ? "cond_fail" : message)
        }
      case .apply(let dst, let callee, let arguments, let site, let substitutions):
        try countStep()
        let values = arguments.map { frame.slots[$0] }
        if let result = try call(frame.slots[callee], values, site: site, substitutions, frame,
                                 continuation: .call(resultSlot: dst)) {
          frame.slots[dst] = result
        } else {
          continue  // The callee's frame runs; the caller resumes after it returns.
        }
      case .tryApply(let callee, let arguments, let site, let substitutions, let normal, let error):
        try countStep()
        let values = arguments.map { frame.slots[$0] }
        if let result = try call(frame.slots[callee], values, site: site, substitutions, frame,
                                 continuation: .tryCall(normal: normal, error: error)) {
          enter(block: normal, argument: result, in: frame)
        }
        continue
      case .partialApply(let dst, let callee, let arguments, let site, let substitutions):
        frame.slots[dst] = .closure(InterpClosure(
          callee: frame.slots[callee], captured: arguments.map { frame.slots[$0] },
          substitutions: frame.substitutions.isEmpty || substitutions.isEmpty
            ? substitutions : substitutions.substitute(with: frame.substitutions),
          site: site))
      case .beginApply(let yields, let token, let callee, let arguments, let site, let substitutions):
        try countStep()
        let values = arguments.map { frame.slots[$0] }
        if try call(frame.slots[callee], values, site: site, substitutions, frame,
                    continuation: .coroutineStart(yieldSlots: yields, tokenSlot: token)) != nil {
          throw limitation("a shim cannot be a coroutine")
        }
        continue
      case .endApply(let dst, let token):
        try countStep()
        try resume(frame.slots[token], .coroutineResumed(resultSlot: dst), unwinding: false)
        continue
      case .abortApply(let token):
        try countStep()
        try resume(frame.slots[token], .coroutineAborted, unwinding: true)
        continue
      case .yield(let values, let resume, let unwind):
        try countStep()
        guard case .coroutineStart(let yieldSlots, let tokenSlot) = frame.continuation else {
          throw limitation("a coroutine yielded twice")
        }
        traceEvent(.yielded, of: frame,
                   "yield \(Tracer.name(of: frame.code.function)) (\(Engine.formatted(values, in: frame)))")
        frames.removeLast()
        let caller = frames.last!
        for (slot, value) in zip(yieldSlots, values) {
          caller.slots[slot] = frame.slots[value]
        }
        caller.slots[tokenSlot] = .coroutine(Coroutine(frame: frame, resumeBlock: resume, unwindBlock: unwind))
        caller.index += 1
        continue
      case .unwind:
        guard case .coroutineAborted = frame.continuation else {
          throw limitation("unwind outside an aborted coroutine")
        }
        traceEvent(.unwound, of: frame, "unwind \(Tracer.name(of: frame.code.function))")
        frames.removeLast()
        frames.last!.index += 1
        continue
      case .branch(let edge):
        try countStep()
        enter(edge, in: frame)
        continue
      case .condBranch(let condition, let onTrue, let onFalse):
        try countStep()
        enter(try integer(frame.slots[condition]).isTrue ? onTrue : onFalse, in: frame)
        continue
      case .switchEnum(let source, let cases, let defaultBlock):
        try countStep()
        guard case .enumCase(let caseIndex, let payload) = frame.slots[source] else {
          throw limitation("switch_enum on \(frame.slots[source])")
        }
        guard let target = cases[caseIndex] ?? defaultBlock else {
          throw limitation("switch_enum has no destination for case \(caseIndex)")
        }
        let arguments = frame.code.blockArguments[target]
        if let payload, cases[caseIndex] != nil, arguments.count == 1 {
          frame.slots[arguments[0]] = payload
        } else if arguments.count == 1, cases[caseIndex] == nil {
          frame.slots[arguments[0]] = frame.slots[source]
        }
        frame.block = target
        frame.index = 0
        traceBlockEntry(frame)
        continue
      case .switchEnumAddr(let address, let cases, let defaultBlock):
        try countStep()
        let value = try Memory.read(try toAddress(frame.slots[address]))
        guard case .enumCase(let caseIndex, _) = value else {
          throw limitation("switch_enum_addr on \(value)")
        }
        guard let target = cases[caseIndex] ?? defaultBlock else {
          throw limitation("switch_enum_addr has no destination for case \(caseIndex)")
        }
        frame.block = target
        frame.index = 0
        traceBlockEntry(frame)
        continue
      case .return(let slot):
        try countStep()
        let value = frame.slots[slot]
        traceEvent(.returned, of: frame,
                   "return \(Tracer.name(of: frame.code.function)) = \(Tracer.format(value))")
        frames.removeLast()
        switch frame.continuation {
        case .entry:
          return value
        case .call(let resultSlot), .coroutineResumed(let resultSlot):
          let caller = frames.last!
          caller.slots[resultSlot] = value
          caller.index += 1
        case .tryCall(let normal, _):
          enter(block: normal, argument: value, in: frames.last!)
        case .coroutineStart, .coroutineAborted:
          throw limitation("a coroutine returned without yielding")
        }
        continue
      case .throw(let slot):
        try countStep()
        let error = slot.map { frame.slots[$0] }
        traceEvent(.threw, of: frame,
                   "throw \(Tracer.name(of: frame.code.function))" + (error.map { " = \(Tracer.format($0))" } ?? ""))
        guard case .tryCall(_, let errorBlock) = frame.continuation else {
          // Only try_apply calls a function that can throw: a throw elsewhere
          // means the program let an error escape main.
          throw programTrap("an error was thrown and not caught")
        }
        frames.removeLast()
        enter(block: errorBlock, argument: error, in: frames.last!)
        continue
      case .unreachable:
        throw programTrap("unreachable executed")
      case .nop:
        break
      case .unsupported(let what):
        throw limitation(what)
      }
      if tracingInsts && !op.leavesInstruction {
        traceInstruction(in: frame)
      }
      frame.index += 1
    }
    fatalError("the interpreter's frame stack emptied without a return")
  }

  /// Continues `frame` at `block`, whose single argument, if it has one,
  /// receives `argument` (the result of a `try_apply`, or its error).
  private mutating func enter(block: Int, argument: InterpValue?, in frame: Frame) {
    let parameters = frame.code.blockArguments[block]
    if let argument, parameters.count == 1 {
      frame.slots[parameters[0]] = argument
    }
    frame.block = block
    frame.index = 0
    traceBlockEntry(frame)
  }

  /// Takes a branch. Block arguments are a parallel copy: every source slot is
  /// read before any target slot is written.
  private mutating func enter(_ edge: Edge, in frame: Frame) {
    let values = edge.arguments.map { frame.slots[$0] }
    for (slot, value) in zip(frame.code.blockArguments[edge.block], values) {
      frame.slots[slot] = value
    }
    frame.block = edge.block
    frame.index = 0
    traceBlockEntry(frame)
  }

  // MARK: - Calls

  /// Calls `callee`. Returns the result if a shim answered the call; returns
  /// nil if it pushed a frame, which continues as `continuation` says.
  private mutating func call(_ callee: InterpValue, _ arguments: [InterpValue], site: Instruction,
                             _ siteSubstitutions: SubstitutionMap, _ caller: Frame,
                             continuation: Frame.Continuation) throws -> InterpValue? {
    let substitutions = caller.substitutions.isEmpty || siteSubstitutions.isEmpty
      ? siteSubstitutions : siteSubstitutions.substitute(with: caller.substitutions)
    var arguments = arguments
    var target = callee
    var targetSite = site
    var targetSubstitutions = substitutions
    var resolution = CallResolution()
    if case .closure(let closure) = callee {
      resolution.throughClosure = true
      // The closure's captures are the callee's last arguments.
      arguments += closure.captured
      target = closure.callee
      targetSite = closure.site
      targetSubstitutions = closure.substitutions
    }
    let function: Function
    let calleeSubstitutions: SubstitutionMap
    switch target {
    case .function(let f):
      function = f
      calleeSubstitutions = targetSubstitutions
    case .witness(let f, let conformance):
      function = f
      resolution.witness = conformance
      calleeSubstitutions = host.witnessSubstitutions(
        applySite: targetSite, witness: f, conformance: conformance, original: targetSubstitutions)
    default:
      throw limitation("call of a callee that is not a function: \(callee)")
    }
    if !function.isDefinition {
      if let shim = Shim(function) {
        resolution.body = .shim
        traceCall(function, arguments, resolution)
        let result = try shim.call(&self, arguments)
        if tracer.level >= .calls {
          emit("return \(Tracer.name(of: function)) = \(Tracer.format(result))", depth: frames.count - 1)
        }
        return result
      }
      if !host.loadBody(of: function) {
        if function.isProgramTerminationPoint {
          throw programTrap("call to @\(function.name), which ends the program")
        }
        throw limitation("no SIL body for @\(function.name), and no shim")
      }
      resolution.body = .loaded
    }
    traceCall(function, arguments, resolution)
    try push(function, arguments: arguments, substitutions: calleeSubstitutions, continuation: continuation)
    return nil
  }

  private mutating func resume(_ token: InterpValue, _ continuation: Frame.Continuation,
                               unwinding: Bool) throws {
    guard case .coroutine(let coroutine) = token else {
      throw limitation("end of a coroutine whose token is \(token)")
    }
    let frame = coroutine.frame
    frame.block = unwinding ? coroutine.unwindBlock : coroutine.resumeBlock
    frame.index = 0
    frame.continuation = continuation
    if frames.count >= limits.frames {
      throw limitation("frame limit of \(limits.frames) reached")
    }
    traceEvent(unwinding ? .unwound : .resumed, of: frame,
               (unwinding ? "abort " : "resume ") + Tracer.name(of: frame.code.function), depth: frames.count - 1)
    frames.append(frame)
    traceBlockEntry(frame)
  }

  private mutating func push(_ function: Function, arguments: [InterpValue],
                             substitutions: SubstitutionMap, continuation: Frame.Continuation) throws {
    if frames.count >= limits.frames {
      throw limitation("frame limit of \(limits.frames) reached")
    }
    let code: DecodedFunction
    if let existing = decoded[function] {
      code = existing
    } else {
      do {
        code = try Decoder.decode(function, assertConfiguration: assertConfiguration)
      } catch let error as DecodeError {
        throw limitation(error.message)
      }
      decoded[function] = code
    }
    if code.blockArguments[0].count != arguments.count {
      throw limitation("@\(function.name) takes \(code.blockArguments[0].count) arguments, called with \(arguments.count)")
    }
    let frame = Frame(code: code, arguments: arguments, substitutions: substitutions,
                      continuation: continuation)
    if tracer.hasFilter {
      frame.traced = (frames.last?.traced ?? false) || tracer.isNamed(function)
    }
    frames.append(frame)
    traceBlockEntry(frame)
  }

  private mutating func countStep() throws {
    steps += 1
    if steps > limits.steps {
      throw limitation("step limit of \(limits.steps) reached")
    }
  }

  // MARK: - Dispatch, globals, builtins

  /// The witness for `member` in `conformance`, after substituting the
  /// conformance with the frame's generic arguments.
  private func witness(of member: DeclRef, in conformance: Conformance, _ frame: Frame) throws -> InterpValue {
    let concrete = frame.substitutions.isEmpty ? conformance : conformance.subst(with: frame.substitutions)
    guard concrete.isConcrete else {
      throw limitation("witness_method on an abstract conformance: \(Tracer.describe(concrete))")
    }
    // Witness tables belong to root conformances; a specialized conformance
    // such as `Range<Int>: Collection` keeps its substitutions for the call.
    guard let table = host.loadWitnessTable(for: concrete.rootConformance) else {
      throw limitation("no witness table for \(Tracer.describe(concrete))")
    }
    for entry in table.entries {
      if case .method(let requirement, let witness) = entry, requirement == member {
        guard let witness else {
          throw limitation("no witness for \(member) in \(Tracer.describe(concrete))")
        }
        return .witness(witness, concrete)
      }
    }
    throw limitation("\(member) is not in the witness table of \(Tracer.describe(concrete))")
  }

  /// A global's storage: created by `alloc_global`, or from the global's
  /// static initializer on first access.
  private mutating func storage(of global: GlobalVariable) throws -> MemoryBlock {
    if let block = globals[global] { return block }
    guard let initializer = global.staticInitValue else {
      throw limitation("global @\(global.name) accessed before it is allocated")
    }
    let block = newBlock(try staticValue(initializer), kind: "global @\(global.name)")
    if let frame = frames.last {
      traceMemory("alloc #\(block.id) global @\(global.name) = \(Tracer.format(block.value))", in: frame)
    }
    globals[global] = block
    return block
  }

  private func staticValue(_ inst: SingleValueInstruction) throws -> InterpValue {
    func operand(_ v: any Value) throws -> InterpValue {
      guard let def = v as? SingleValueInstruction else {
        throw limitation("static initializer operand \(v)")
      }
      return try staticValue(def)
    }
    switch inst {
    case let i as IntegerLiteralInst:
      guard let value = Decoder.integerValue(i) else {
        throw limitation("static initializer literal wider than 64 bits")
      }
      return .int(value)
    case is StructInst, is TupleInst:
      return .aggregate(try inst.operands.values.map { try operand($0) })
    case let i as EnumInst:
      return .enumCase(i.caseIndex, try i.payload.map { try operand($0) })
    default:
      throw limitation("static initializer instruction not implemented: `\(Engine.text(of: inst))`")
    }
  }

  private func evaluate(_ op: BuiltinOp, _ arguments: [InterpValue]) throws -> InterpValue {
    switch op {
    case .pointerToInt:
      guard case .rawPointer(let p) = arguments[0] else {
        throw limitation("ptrtoint of \(arguments[0])")
      }
      return .pointerWord(p)
    case .intToPointer:
      guard case .pointerWord(let p) = arguments[0] else {
        throw limitation("inttoptr of \(arguments[0]), which was not made from a pointer")
      }
      return .rawPointer(p)
    case .isSameMetatype:
      guard case .metatype(let a) = arguments[0], case .metatype(let b) = arguments[1] else {
        throw limitation("is_same_metatype of \(arguments[0]) and \(arguments[1])")
      }
      return .int(IntValue(a == b))
    default:
      do {
        return try Builtins.evaluate(op, try arguments.map { try integer($0) })
      } catch let error as BuiltinError {
        throw programTrap(error.message)
      }
    }
  }

  // MARK: - Helpers

  private func integer(_ value: InterpValue) throws -> IntValue {
    switch value {
    case .int(let i): return i
    case .pointerWord: throw limitation("integer value of a pointer")
    default: throw limitation("expected an integer, found \(value)")
    }
  }

  private func toAddress(_ value: InterpValue) throws -> Address {
    guard case .address(let a) = value else {
      throw limitation("expected an address, found \(value)")
    }
    return a
  }

  func programTrap(_ message: String) -> Trap {
    Trap(isProgramTrap: true, message: message)
  }

  func limitation(_ message: String) -> Trap {
    Trap(isProgramTrap: false, message: message)
  }

  /// An instruction as SIL text: its first line, without the trailing
  /// `// user:` comment.
  static func text(of inst: Instruction) -> String {
    let line = inst.description.split(separator: "\n").first.map(String.init) ?? ""
    var end = line.endIndex
    if let comment = line.indices.first(where: { line[$0...].hasPrefix(" //") }) {
      end = comment
    }
    let body = line[..<end]
    let start = body.firstIndex(where: { $0 != " " }) ?? body.endIndex
    let last = body.lastIndex(where: { $0 != " " }).map { body.index(after: $0) } ?? start
    return String(body[start..<max(start, last)])
  }

  /// The minimum platform version the program is compiled for.
  var deploymentTarget: (Int, Int, Int) { host.deploymentTarget }

  mutating func write(byte: UInt8) {
    output.append(byte)
    if tracer.level >= .calls {
      emit("out \(Tracer.quoted([byte]))", depth: frames.count - 1)
    }
  }

  // MARK: - Tracing

  private mutating func newBlock(_ value: InterpValue = .uninitialized, kind: String) -> MemoryBlock {
    blockCount += 1
    return MemoryBlock(value, kind: kind, id: blockCount)
  }

  /// The trace level in `frame`: the chosen level inside the traced
  /// functions, at most `.calls` elsewhere.
  private func level(in frame: Frame) -> TraceLevel {
    frame.traced ? tracer.level : min(tracer.level, .calls)
  }

  private func emit(_ text: String, depth: Int) {
    tracer.emit(step: steps, depth: depth, text)
  }

  private static func formatted(_ slots: [Slot], in frame: Frame) -> String {
    slots.map { Tracer.format(frame.slots[$0]) }.joined(separator: ", ")
  }

  /// A call, at the caller's depth.
  private mutating func traceCall(_ function: Function, _ arguments: [InterpValue],
                                  _ resolution: CallResolution) {
    tracer.record(RecentEvent(step: steps, depth: frames.count - 1, kind: .call(resolution),
                              function: function))
    if tracer.level >= .calls {
      let args = arguments.map { Tracer.format($0) }.joined(separator: ", ")
      emit("call \(Tracer.name(of: function))(\(args)) \(resolution.description)", depth: frames.count - 1)
    }
  }

  /// A return, throw, yield, or coroutine event of `frame`, at the depth of
  /// the call that started it (one less than the frame's own).
  private mutating func traceEvent(_ kind: RecentEvent.Kind, of frame: Frame, _ text: @autoclosure () -> String,
                                   depth: Int? = nil) {
    let at = depth ?? max(0, frames.count - 2)
    tracer.record(RecentEvent(step: steps, depth: at, kind: kind, function: frame.code.function))
    if tracer.level >= .calls {
      emit(text(), depth: at)
    }
  }

  /// The block `frame` now runs, with its arguments.
  private mutating func traceBlockEntry(_ frame: Frame) {
    tracer.record(RecentEvent(step: steps, depth: frames.count - 1, kind: .enter(block: frame.block),
                              function: frame.code.function))
    if tracer.level >= .blocks && level(in: frame) >= .blocks {
      let arguments = frame.code.blockArguments[frame.block].map {
        "%\($0) = \(Tracer.format(frame.slots[$0]))"
      }
      emit("bb\(frame.block)(\(arguments.joined(separator: ", ")))", depth: frames.count - 1)
    }
  }

  /// The instruction `frame` just executed, with the values it produced,
  /// then its memory events.
  private mutating func traceInstruction(in frame: Frame) {
    let inst = frame.currentInstruction
    let results = frame.code.results[frame.block][frame.index]
    let values = results.isEmpty ? "" : "  // " + Engine.formatted(results, in: frame)
    emit(Engine.text(of: inst) + values, depth: frames.count - 1)
    flushMemoryEvents()
  }

  private mutating func traceMemory(_ text: @autoclosure () -> String, in frame: Frame) {
    if tracer.level >= .memory && level(in: frame) >= .memory {
      tracer.pendingMemory.append(text())
    }
  }

  private mutating func flushMemoryEvents() {
    if tracer.pendingMemory.isEmpty { return }
    for line in tracer.pendingMemory {
      emit(line, depth: frames.count - 1)
    }
    tracer.pendingMemory.removeAll()
  }
}
