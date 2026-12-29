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

/// The values of a once token, the `Builtin.Word` that `builtin "once"`
/// takes: zero, as native memory starts, until the builtin calls its
/// initializer; `running` while the initializer runs; and `done`, all ones,
/// as `dispatch_once` marks a predicate it has run.
private enum OnceToken {
  static let notRun: Int64 = 0
  static let running: Int64 = 1
  static let done: Int64 = -1

  /// Whether `value` is one of the states.
  static func isState(_ value: Int64) -> Bool { value == notRun || value == running || value == done }
}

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
    /// The initializer `builtin "once"` calls for its token: its return
    /// marks the token done, and the caller resumes after the builtin, with
    /// the builtin's result in `resultSlot`.
    case once(resultSlot: Slot, token: Address)
    /// A deinit that a destroy in the caller runs (`DeinitCall`): its return
    /// deallocates `argument`, the memory it took an indirect `self` in if
    /// the destroy made that, and goes on with the rest of the destroy,
    /// `remaining` (`DeinitWork`); after the last deinit, the caller finishes
    /// the destroy as `after` says and resumes after it.
    case deinitCall(remaining: [DeinitWork], argument: MemoryBlock?, after: AfterDeinits)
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

  /// `conformance`, which may mention the function's archetypes, in this
  /// activation.
  func substitute(_ conformance: Conformance) -> Conformance {
    substitutions.isEmpty ? conformance : conformance.subst(with: substitutions)
  }
}

/// What kind of stop a run came to; the raw values are the names
/// -interpret-sil-stop-json gives them. (Sendable for the stop errors, which
/// are Errors: Swift 6.4 only warns where a public type in an Error is not
/// Sendable, even with -warnings-as-errors, but later compilers reject it.)
public enum StopKind: String, Sendable {
  /// The program does something the interpreter cannot interpret yet, or a
  /// limit is reached.
  case limitation
  /// The program reaches a result that LLVM leaves undefined, where native
  /// code does not trap but keeps whatever the hardware gives: division by
  /// zero, `int_ctlz` of 0 with the zero-is-poison flag, a throw to a caller
  /// that does not catch it (`Roadmap.md` decision 10). The run stops as for
  /// a limitation.
  case undefined
  /// A trap of the program itself (`cond_fail`, `unreachable`, a fatal
  /// error), which compiled code ends with a trap instruction.
  case trap
  /// A failure of the program that compiled code ends with `abort()`
  /// (SIGABRT), as the runtime's exclusivity checking does.
  case abort

  /// Whether the program itself failed, rather than the interpreter.
  public var isProgramFailure: Bool { self == .trap || self == .abort }
}

/// What a stop is about, a closed list for tools that sort stops, such as
/// the pass's `-interpret-sil-stop-json` record. The raw values are the
/// record's.
public enum StopCategory: String, Sendable {
  /// An instruction the interpreter does not implement.
  case instruction
  /// A builtin the interpreter does not implement.
  case builtin
  /// Another construct the decoder refuses: an operand or type it does not
  /// model, a body it cannot decode, or a global's static initializer it
  /// cannot evaluate.
  case decoder
  /// A limit of the run: steps, frames, the values frames hold, or closures
  /// nested.
  case limit
  /// A memory access the interpreter's model gives no meaning to: a read of
  /// uninitialized or deallocated memory, a payload of another case, memory
  /// reinterpreted as another type, a pointer `address_to_pointer` did not
  /// make, or a global read before it is allocated.
  case memory
  /// An operation whose result is undefined: a builtin, such as division by
  /// zero, or a throw to a caller that does not catch it.
  case operation
  /// Another trap or abort of the program: `cond_fail`, `unreachable`, a
  /// fatal error, an exclusivity conflict.
  case program
  /// Anything else the interpreter cannot run, met as the program runs.
  case run
}

/// An error that stops a run: what kind of stop it is, what it is about,
/// and why. The engine's own `Trap`, and the errors of its parts (builtins,
/// floats, memory, the decoder), which `Engine.run` turns into a stop where
/// it catches them.
protocol StopReason: Error {
  var kind: StopKind { get }
  var category: StopCategory { get }
  var message: String { get }
}

/// Why execution stops early, as thrown inside the engine. The frames are
/// not part of it: `Engine.run` reads them from the frame stack where it
/// catches the error, which is the stack the error was thrown from.
struct Trap: StopReason {
  let kind: StopKind
  let category: StopCategory
  let message: String
}

/// One frame of a stop's backtrace: the function and the instruction it was
/// executing (for a caller, the call).
public struct StopFrame {
  public let function: Function
  public let instruction: Instruction

  /// The function's name as traces show it (`Tracer.name(of:)`).
  public var functionName: String { Tracer.name(of: function) }
}

/// Why a run stopped before the function returned.
public struct Stop {
  public let kind: StopKind
  public let category: StopCategory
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
  /// Interpreted frames live on the engine's own stack, not the host's, so
  /// this only has to be deeper than recursion compiled code finishes on a
  /// default 8 MB stack: about 150,000 calls of a small function at -Onone.
  var frames = 500_000
  /// A closure that captures a closure is a chain of values; releasing one
  /// recurses on the compiler's own stack once per link, so a chain must stay
  /// well within it.
  var closureDepth = 10_000
  /// The values of all unfinished frames, on the stack or in suspended
  /// coroutines. A frame has a slot for each value of its function, about 32
  /// bytes, so the frame limit alone would let deep recursion in a function
  /// with many values take gigabytes; this keeps it to about 256 MB. (A
  /// compiled frame grows with its function as well.)
  var frameValues = 8_000_000
}

/// Interprets SIL functions. A call is answered by a shim (`Shims.swift`)
/// if there is one; otherwise a function without a body is deserialized from
/// its module, and if that fails the call stops the run. The engine is
/// generic over its host, so a client that sees the engine's code can
/// specialize it for its host.
public struct Engine<Host: InterpreterHost> {
  private var decoded: [Function: DecodedFunction] = [:]
  private var frames: [Frame] = []
  private var globals: [GlobalVariable: MemoryBlock] = [:]
  private var steps = 0
  private let limits: Limits
  private let assertConfiguration: Int
  private var tracer: Tracer
  private var blockCount = 0
  /// Releases blocks one at a time, however long a chain of them is.
  private let releaser = BlockReleaser()
  /// The open dynamic accesses that are tracked, innermost last.
  private var openAccesses: [OpenAccess] = []
  /// `witness_method` results, per instruction and generic arguments of the
  /// activation, so that a known one substitutes nothing.
  private var witnesses: [SiteKey: InterpValue] = [:]
  /// The substitutions of calls and closures in generic activations, per
  /// instruction and generic arguments of the activation.
  private var substitutedMaps: [SiteKey: SubstitutionMap] = [:]
  /// The types of `metatype` and `unchecked_addr_cast` in generic
  /// activations, per function, type and substitutions.
  private var substitutedTypes: [FrameTypeKey: CanonicalType] = [:]
  /// The substitutions of calls through a witness.
  private var witnessSubstitutions: [WitnessSubstitutionsKey: SubstitutionMap] = [:]
  /// `sizeof`, `strideof` and `alignof` results and runtime enum tags, per
  /// instruction and generic arguments of the activation (and case, for a
  /// tag).
  private var typeQueries: [TypeQueryKey: Int] = [:]
  /// The answers to OS version queries, per query and version.
  private var osVersionAnswers: [OSVersionKey: OSVersionAnswer] = [:]
  /// The operands of the integer builtin being evaluated, in an array kept
  /// for them, so that evaluating one allocates none.
  private var integerOperands: [IntValue] = []
  /// The generic types destroys check for deinits, lowered in an
  /// activation, per function, type and substitutions; nil where the type
  /// is copyable, which runs no deinit. Cached since a generic
  /// `T: ~Copyable` mostly stands for a copyable type.
  private var deinitTypes: [FrameTypeKey: SIL.`Type`?] = [:]
  /// The C++ values that allocations would hold, per function, type and
  /// substitutions (`checkCxxValues`).
  private var cxxValues: [FrameTypeKey: CxxValue?] = [:]
  /// The lowered types of SIL values in generic activations
  /// (`substituteLowered`), per function, type and substitutions.
  private var loweredTypes: [FrameTypeKey: CanonicalType] = [:]
  /// Whether a shim answers for a function the module does not define.
  private var shims: [Function: Shim?] = [:]
  /// Bytes the program wrote through `putchar` that the host does not have
  /// yet. The host gets them at each newline, and whenever `outputChunk` of
  /// them wait, as C writes a line-buffered stream, so the output appears
  /// while the program runs and the compiler holds little of it.
  private var pendingOutput: [UInt8] = []
  private static var outputChunk: Int { 4096 }
  /// Whether the program's output is empty or ends with a newline.
  public private(set) var outputEndsLine = true
  /// The slots of the unfinished frames (`Limits.frameValues`).
  private var frameValues = 0
  /// Last, so the fields before it keep fixed offsets in unspecialized code.
  private let host: Host

  /// `assertConfiguration` is the value of the `assert_configuration`
  /// builtin: 0 for debug, 1 for release, 2 for unchecked.
  /// `stepLimit` replaces the default limit of steps (`Limits.steps`).
  public init(host: Host, assertConfiguration: Int, trace: TraceOptions = TraceOptions(),
              stepLimit: Int? = nil) {
    self.host = host
    var limits = Limits()
    if let stepLimit {
      limits.steps = stepLimit
    }
    self.limits = limits
    self.assertConfiguration = assertConfiguration
    self.tracer = Tracer(trace)
  }

  /// The events before the run stopped, oldest first, as trace lines
  /// (`TraceOptions.recentEvents` of them at most).
  public func recentEvents() -> [String] {
    tracer.recentLines()
  }

  /// The steps the run took: terminators plus calls (`Limits.steps`).
  public var stepCount: Int { steps }

  /// Interprets `function`. Its arguments are values the interpreter cannot
  /// look into, one per description: the program may pass them on, but any
  /// other use stops the run.
  public mutating func run(_ function: Function, opaqueArguments: [String]) -> Outcome {
    let outcome: Outcome
    do {
      try push(function, arguments: opaqueArguments.map { .opaque($0) },
               substitutions: SubstitutionMap(), continuation: .entry)
      let value = try loop()
      // Output the host cannot take is not the program's output.
      try flushOutput()
      outcome = .returned(integer: value.unwrappedInt.map { Int($0.signed) }, description: value.description)
    } catch let reason as any StopReason {
      // The output before the stop, which stands whether or not it is
      // written.
      try? flushOutput()
      outcome = .stopped(stop(reason))
    } catch {
      // stop-coverage: every error the engine throws is a StopReason; this catch only completes the do
      outcome = .stopped(stop(limitation("\(error)")))
    }
    releaseFrames()
    return outcome
  }

  /// Frees the frames a stopped run leaves behind, with the coroutines they
  /// hold suspended, without recursing on the compiler's stack once per
  /// frame. Swift frees a chain of references by recursion, and a stop can
  /// leave long chains: a suspended coroutine's frame holds the token of each
  /// coroutine it started, and a closure that captures an address holds
  /// memory of an outer frame, which can hold a closure that does the same.
  /// A frame's values are released before those of the frames further out,
  /// which still hold the rest of such a chain, so each release stops there.
  private mutating func releaseFrames() {
    var dying = frames
    frames.removeAll()
    openAccesses.removeAll()
    // The suspended coroutines, each after the frame that holds its token.
    var next = 0
    while next < dying.count {
      for case .coroutine(let coroutine) in dying[next].slots {
        if let suspended = coroutine.frame {
          coroutine.frame = nil
          dying.append(suspended)
        }
      }
      next += 1
    }
    while let frame = dying.popLast() {
      frame.slots.removeAll()
    }
  }

  private func stop(_ reason: any StopReason) -> Stop {
    Stop(kind: reason.kind, category: reason.category, message: reason.message,
         backtrace: frames.reversed().map {
           StopFrame(function: $0.code.function, instruction: $0.currentInstruction)
         })
  }

  // MARK: - The loop

  private mutating func loop() throws -> InterpValue {
    while let frame = frames.last {
      let op = frame.code.code[frame.block][frame.index]
      let tracingInsts = level(in: frame) >= .insts
      if tracingInsts {
        flushMemoryEvents()
        if op.leavesInstruction {
          emit(frame.code.text(of: frame.currentInstruction), depth: frames.count - 1)
        }
      }
      do {
        if try evaluateValue(op, &frame.slots, in: frame) {
          if tracingInsts {
            traceInstruction(in: frame)
          }
          frame.index += 1
          continue
        }
        switch op {
        case .integerLiteral, .floatLiteral, .stringLiteral, .functionRef, .aggregate, .extract, .destructure,
             .enumValue, .uncheckedEnumData, .selectEnum, .builtin, .floatBuiltin, .pointerToWord,
             .wordToPointer, .sameMetatype, .bitCast, .constant, .forward:
          preconditionFailure("evaluateValue handles it")

        // Values in the frame's generic context
        case .metatype(let dst, let type):
          frame.slots[dst] = .metatype(substitute(type, in: frame))
        case .valueMetatype(let dst, let type):
          let metatype = substitute(type, in: frame)
          let instance = metatype.instanceTypeOfMetatype
          guard Decoder.isDynamicTypeStatic(instance) else {
            throw limitation("value_metatype of a value of type \(instance.printedName), "
                             + "whose dynamic type the interpreter does not know yet")
          }
          frame.slots[dst] = .metatype(metatype)
        case .witnessMethod(let dst, let conformance, let member):
          frame.slots[dst] = try witness(of: member, in: conformance, frame)
        case .enumTag(let dst, let source, let type):
          frame.slots[dst] = try enumTag(of: frame.slots[source], type: type, frame)
        case .layout(let dst, let query, let type, let width):
          let key = TypeQueryKey(site: ObjectIdentifier(frame.currentInstruction), substitutions: frame.substitutions)
          let value = try typeQuery(key,
                                    else: "the layout of \(frame.substitute(type).printedName) is not known statically") { host in
            // Lowered maximally abstracted, as IRGen and SimplifyBuiltin lower
            // the type of the `sizeof` builtins.
            host.layout(query, of: frame.substitute(type).loweredType(in: frame.code.function, maximallyAbstracted: true))
          }
          frame.slots[dst] = .int(IntValue(bits: UInt64(value), width: width))
        case .osVersionAtLeast(let dst, let arguments, let query):
          let atLeast = try osVersionAtLeast(query, arguments.lazy.map { frame.slots[$0] },
                                             madeIn: frame.code.function)
          frame.slots[dst] = .int(IntValue(bits: atLeast ? 1 : 0, width: 32))
        case .addressCast(let dst, let source, let from, let to):
          // Compared as lowered types, as the pointer instructions compare
          // theirs: substituting `Int.Type` for a `T` gives the formal
          // `Int.Type`, where the cast's own type says `@thick Int.Type`.
          let (concreteFrom, concreteTo) = (substituteLowered(from, in: frame), substituteLowered(to, in: frame))
          guard concreteFrom == concreteTo else {
            throw limitation("unchecked_addr_cast from \(concreteFrom.printedName) to \(concreteTo.printedName) "
                             + "reinterprets memory, which the interpreter does not model yet", category: .memory)
          }
          frame.slots[dst] = frame.slots[source]
        case .addressToPointer(let dst, let address, let type):
          let a = try toAddress(frame.slots[address])
          frame.slots[dst] = .rawPointer(Pointer(address: a, byteOffset: 0, type: substituteLowered(type, in: frame)))
        case .pointerToAddress(let dst, let pointer, let type):
          guard case .rawPointer(let p) = frame.slots[pointer] else {
            throw limitation("pointer_to_address of \(frame.slots[pointer])")
          }
          guard p.byteOffset == 0, let kept = p.type else {
            throw limitation("pointer_to_address of pointer \(p), which address_to_pointer did not make",
                             category: .memory)
          }
          let concrete = substituteLowered(type, in: frame)
          guard kept == concrete else {
            throw limitation("pointer_to_address as \(concrete.printedName) of a pointer to \(kept.printedName) "
                             + "reinterprets memory, which the interpreter does not model yet", category: .memory)
          }
          frame.slots[dst] = .address(p.address)
        case .beginAccess(let dst, let source, let modify, let tracked):
          let address = try toAddress(frame.slots[source])
          try beginAccess(to: address, modify: modify, tracked: tracked, frame: frame, slot: dst)
          frame.slots[dst] = frame.slots[source]
        case .endAccess(let access):
          if let index = openAccesses.lastIndex(where: { $0.frame === frame && $0.slot == access }) {
            openAccesses.remove(at: index)
          }

        // Memory
        case .allocStack(let dst, let cxxCheck):
          try checkCxxValues(cxxCheck, in: frame)
          let block = newBlock(kind: "stack allocation")
          traceMemory("alloc #\(block.id) stack", in: frame)
          frame.slots[dst] = .address(Address(block))
        case .deallocStack(let address):
          // An on-stack closure (partial_apply [on_stack]) is deallocated too;
          // it holds no interpreter memory.
          if case .address(let a) = frame.slots[address] {
            // A second dealloc_stack of the block (-sil-verify-none) stops,
            // as any other access to it does.
            try Memory.checkLive(a)
            a.block.deallocate()
            traceMemory("dealloc #\(a.block.id)", in: frame)
          }
        case .allocGlobal(let global, let cxxCheck):
          try checkCxxValues(cxxCheck, in: frame)
          // Its storage could come from an earlier `alloc_global`, a static
          // initializer, or a once token's zero; SIL leaves another
          // `alloc_global` then undefined, and addresses of the old storage
          // would outlive it.
          guard globals[global] == nil else {
            throw limitation("alloc_global of @\(global.name), which already has storage", category: .memory)
          }
          let block = newBlock(kind: "global @\(global.name)")
          traceMemory("alloc #\(block.id) global @\(global.name)", in: frame)
          globals[global] = block
        case .globalAddr(let dst, let global, let onceToken):
          frame.slots[dst] = .address(Address(try storage(of: global, onceToken: onceToken)))
        case .project(let dst, let base, let component):
          frame.slots[dst] = .address(try toAddress(frame.slots[base]).appending(component))
        case .load(let dst, let address, let take):
          let a = try toAddress(frame.slots[address])
          frame.slots[dst] = try readMemory(a, in: frame)
          if take {
            try takeMemory(a, in: frame)
          }
        case .selectEnumAddr(let dst, let address, let cases, let defaultResult):
          // Read as switch_enum_addr reads, with the checks of any read.
          let value = try Memory.read(try toAddress(frame.slots[address]))
          guard case .enumCase(let caseIndex, _) = value else {
            throw limitation("select_enum_addr on \(value)")
          }
          guard let result = cases[caseIndex] ?? defaultResult else {
            throw limitation("select_enum_addr has no result for case \(caseIndex)")
          }
          frame.slots[dst] = frame.slots[result]
        case .store(let source, let address, let destroyed):
          let a = try toAddress(frame.slots[address])
          let deinits = try valueDeinits(destroyed, destroying: try Memory.read(a), in: frame)
          try writeMemory(frame.slots[source], to: a, in: frame)
          // The old value goes after the new one is stored, as IRGen assigns.
          if try runDeinits(deinits, after: .nothing, in: frame) {
            continue
          }
        case .storeBorrow(let dst, let source, let address):
          let a = try toAddress(frame.slots[address])
          try writeMemory(frame.slots[source], to: a, in: frame)
          frame.slots[dst] = frame.slots[address]
        case .zeroMemory(let dst, let address, let value):
          try writeMemory(value, to: try toAddress(frame.slots[address]), in: frame)
          frame.slots[dst] = .aggregate([])
        case .copyAddr(let source, let destination, let take, let destroyed):
          let from = try toAddress(frame.slots[source])
          let to = try toAddress(frame.slots[destination])
          let deinits = try memoryDeinits(destroyed, destroying: try Memory.read(to), at: to, in: frame)
          // The old value's deinits run in place before the copy, as IRGen
          // assigns a type with a deinit (`assignWithTake`). (A struct without
          // one it assigns field by field, each field's deinits before its
          // copy; a deinit that reads the memory being assigned could tell.)
          if try runDeinits(deinits, after: .copy(from: from, to: to, take: take), in: frame) {
            continue
          }
        case .destroyAddr(let address, let destroyed):
          let a = try toAddress(frame.slots[address])
          let deinits = try memoryDeinits(destroyed, destroying: try Memory.read(a), at: a, in: frame)
          if try runDeinits(deinits, after: .uninitialize(a), in: frame) {
            continue
          }
        case .destroyValue(let source, let type, let ownDeinitDropped):
          let deinits = try valueDeinits(type, destroying: frame.slots[source], in: frame,
                                         ownDeinitDropped: ownDeinitDropped)
          if try runDeinits(deinits, after: .nothing, in: frame) {
            continue
          }
        case .injectEnum(let address, let caseIndex):
          // init_enum_data_addr may already have selected the case and written
          // its payload; otherwise this is a case without a payload.
          let a = try toAddress(frame.slots[address])
          if case .enumCase(caseIndex, _)? = Memory.peek(a) {
            break
          }
          try Memory.write(a, .enumCase(caseIndex, nil))
          traceMemory("write \(Tracer.format(a)) = case \(caseIndex)", in: frame)

        // Calls and control flow
        case .condFail(let condition, let message):
          if try integer(frame.slots[condition]).isTrue {
            throw programTrap(message.isEmpty ? "cond_fail" : message)
          }
        case .apply(let dst, let callee, let arguments, let site, let substitutions):
          if let result = try call(slots: callee, arguments, site: site, substitutions, frame,
                                   continuation: .call(resultSlot: dst)) {
            frame.slots[dst] = result
          } else {
            continue  // The callee's frame runs; the caller resumes after it returns.
          }
        case .once(let dst, let token, let initializer, let context, let site):
          let address = try onceToken(frame.slots[token])
          let state = try onceState(at: address)
          switch state.signed {
          case OnceToken.notRun:
            try setOnceToken(address, to: OnceToken.running, width: state.width, in: frame)
            flushMemoryEvents()  // The write comes before the call.
            // `once` leaves the initializer's context undefined.
            let argument = context.map { frame.slots[$0] } ?? .opaque("context of builtin \"once\"")
            if try call(frame.slots[initializer], [argument], site: site, SubstitutionMap(), frame,
                        continuation: .once(resultSlot: dst, token: address)) == nil {
              continue  // The initializer's frame runs; the caller resumes after it returns.
            }
            // A shim ran the initializer.
            try setOnceToken(address, to: OnceToken.done, width: state.width, in: frame)
          case OnceToken.running:
            // Natively `swift_once`, which is `dispatch_once` on Darwin,
            // traps on a token used again while its initializer runs;
            // elsewhere it aborts, deadlocks, waits forever, or skips the
            // initializer (`Host.onceTrapsOnReentry`), so the run stops.
            guard host.onceTrapsOnReentry else {
              throw limitation(
                "builtin \"once\" of a token whose initializer is running, on a target whose swift_once does not trap")
            }
            throw programTrap("builtin \"once\" of a token whose initializer is running")
          default:
            break
          }
          frame.slots[dst] = .aggregate([])
        case .tryApply(let callee, let arguments, let site, let substitutions, let normal, let error):
          if let result = try call(slots: callee, arguments, site: site, substitutions, frame,
                                   continuation: .tryCall(normal: normal, error: error)) {
            enter(block: normal, argument: result, in: frame)
          }
          continue
        case .partialApply(let dst, let callee, let arguments, let site, let substitutions, let owned,
                           let defersOwned, let moved):
          // The interpreter does not track when an escaping closure's context
          // is released, so a capture whose destroy would run a deinit then
          // stops the run where the closure is made. An on-stack closure
          // called at most once is destroyed where it ends, so it stops there:
          // if no call took the capture, for its deinit, and if one did, since
          // compiled code then destroys the capture again.
          var pendingRelease: PendingRelease?
          for capture in owned {
            let held = frame.slots[capture.slot]
            // Every address the context owns is moved below, which needs it
            // to be an address too.
            let address = capture.isAddress ? try toAddress(held) : nil
            // A closure's release finds no deinits, only stops (T5.2).
            guard let whole = destroyedType(capture.type, in: frame),
                  case .failure(let stop) = deinitCalls(destroying: try address.map(Memory.read) ?? held, of: whole,
                                                        in: frame.code.function,
                                                        DeinitSubject(whole: whole, releasingClosure: true)) else {
              continue
            }
            guard defersOwned else {
              throw stop
            }
            pendingRelease = PendingRelease(stop: stop)
            break
          }
          var captured = arguments.map { frame.slots[$0] }
          // The context takes the value of an address it owns, which leaves
          // the memory uninitialized for the caller to reuse or deallocate.
          for index in moved {
            let source = try toAddress(captured[index])
            let context = newBlock(try Memory.read(source), kind: "closure context")
            try Memory.write(source, .uninitialized)
            traceMemory("take \(Tracer.format(source)) into context #\(context.id)", in: frame)
            captured[index] = .address(Address(context))
          }
          let depth = 1 + captured.reduce(frame.slots[callee].closureDepth) { max($0, $1.closureDepth) }
          if depth > limits.closureDepth {
            throw limitation("closures nested more than \(limits.closureDepth) deep", category: .limit)
          }
          frame.slots[dst] = .closure(InterpClosure(
            callee: frame.slots[callee], captured: captured, substitutions: substitute(substitutions, at: site, in: frame),
            site: site, depth: depth, pendingRelease: pendingRelease))
        case .beginApply(let yields, let token, let callee, let arguments, let site, let substitutions):
          if try call(slots: callee, arguments, site: site, substitutions, frame,
                      continuation: .coroutineStart(yieldSlots: yields, tokenSlot: token)) != nil {
            throw limitation("a shim cannot be a coroutine")
          }
          continue
        case .endApply(let dst, let token):
          try countStep()
          try resume(frame.slots[token], .coroutineResumed(resultSlot: dst))
          continue
        case .abortApply(let token):
          try countStep()
          try resume(frame.slots[token], .coroutineAborted)
          continue
        case .yield(let values, let resume, let unwind):
          try countStep()
          let yieldSlots: [Slot], tokenSlot: Slot
          switch frame.continuation {
          case .coroutineStart(let slots, let token):
            (yieldSlots, tokenSlot) = (slots, token)
          case .coroutineResumed, .coroutineAborted:
            throw limitation("a coroutine yielded twice")
          case .entry, .call, .tryCall, .once, .deinitCall:
            // Only a coroutine `main` gets here: the parser rejects `apply`
            // and `try_apply` of a coroutine.
            throw limitation("a yield in a function that no begin_apply started")
          }
          traceEvent(.yielded, of: frame,
                     "yield \(Tracer.name(of: frame.code.function)) (\(Engine.formatted(values, in: frame)))")
          frames.removeLast()
          let caller = try callerFrame()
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
          popFinishedFrame()
          try callerFrame().index += 1
          continue
        case .branch(let edge):
          try countStep()
          enter(edge, in: frame)
          continue
        case .condBranch(let condition, let onTrue, let onFalse):
          try countStep()
          enter(try integer(frame.slots[condition]).isTrue ? onTrue : onFalse, in: frame)
          continue
        case .switchEnum(let source, let cases, let defaultBlock, let defaultTakesPayload):
          try countStep()
          guard case .enumCase(let caseIndex, let payload) = frame.slots[source] else {
            throw limitation("switch_enum on \(frame.slots[source])")
          }
          let caseTarget = cases[caseIndex]
          guard let target = caseTarget ?? defaultBlock else {
            throw limitation("switch_enum has no destination for case \(caseIndex)")
          }
          // A case block takes the payload; the default block takes the
          // payload of the one case it stands for, or the enum itself.
          let argument: InterpValue?
          if caseTarget != nil {
            argument = payload
          } else if defaultTakesPayload {
            guard let payload else {
              throw limitation("switch_enum default takes a payload, but case \(caseIndex) has none")
            }
            argument = payload
          } else {
            argument = frame.slots[source]
          }
          enter(block: target, argument: argument, in: frame)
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
          jump(to: target, in: frame)
          continue
        case .return(let slot):
          try countStep()
          // Before the frame leaves the stack, so that the stop shows it.
          switch frame.continuation {
          case .coroutineStart:
            throw limitation("a coroutine returned without yielding")
          case .coroutineAborted:
            throw limitation("an aborted coroutine returned instead of unwinding")
          case .entry, .call, .tryCall, .coroutineResumed, .once, .deinitCall:
            break
          }
          let value = frame.slots[slot]
          traceEvent(.returned, of: frame,
                     "return \(Tracer.name(of: frame.code.function)) = \(Tracer.format(value))")
          popFinishedFrame()
          switch frame.continuation {
          case .entry:
            return value
          case .call(let resultSlot), .coroutineResumed(let resultSlot):
            let caller = try callerFrame()
            caller.slots[resultSlot] = value
            caller.index += 1
          case .tryCall(let normal, _):
            try enter(block: normal, argument: value, in: callerFrame())
          case .once(let resultSlot, let token):
            let caller = try callerFrame()
            // The token is read again, as the initializer can write it (its
            // own `global_addr` of the token's global reaches the token): one
            // it left holding no state stops, as at the `once`.
            let state = try onceState(at: token)
            try setOnceToken(token, to: OnceToken.done, width: state.width, in: caller)
            caller.slots[resultSlot] = .aggregate([])
            caller.index += 1
          case .deinitCall(let remaining, let argument, let after):
            let caller = try callerFrame()
            if let argument {
              argument.deallocate()
              traceMemory("dealloc #\(argument.id)", in: caller)
            }
            if try !runDeinits(remaining, after: after, in: caller) {
              caller.index += 1
            }
          case .coroutineStart, .coroutineAborted:
            preconditionFailure("checked before the frame finished")
          }
          continue
        case .throw(let slot):
          try countStep()
          let error = slot.map { frame.slots[$0] }
          traceEvent(.threw, of: frame,
                     "throw \(Tracer.name(of: frame.code.function))" + (error.map { " = \(Tracer.format($0))" } ?? ""))
          guard case .tryCall(_, let errorBlock) = frame.continuation else {
            // Only try_apply calls a function that can throw. A throw out of
            // an apply [nothrow], or out of the entry point, returns to code
            // that reads no error: compiled code runs on with whatever the
            // registers hold.
            throw undefinedResult("an error was thrown where no try_apply catches it: the result is undefined")
          }
          popFinishedFrame()
          try enter(block: errorBlock, argument: error, in: callerFrame())
          continue
        case .unreachable:
          throw programTrap("unreachable executed")
        case .trap(let message):
          // stop-coverage: passes on a trap op's message; each is listed at its own site in the decoder
          throw programTrap(message)
        case .nop:
          break
        case .unsupported(let what, let category):
          // stop-coverage: passes on an unsupported op's text; each is listed at its own site in the decoder
          throw limitation("\(what): `\(frame.code.text(of: frame.currentInstruction))`", category: category)
        }
      } catch {
        // An op traced after it runs did not get there; show where it stopped.
        if tracingInsts && !op.leavesInstruction {
          emit(frame.code.text(of: frame.currentInstruction) + "  // stopped", depth: frames.count - 1)
        }
        throw error
      }
      if tracingInsts && !op.leavesInstruction {
        traceInstruction(in: frame)
      }
      frame.index += 1
    }
    fatalError("the interpreter's frame stack emptied without a return")
  }

  /// Evaluates an op that computes a value from its operands alone, the same
  /// way in a function body and in a global's static initializer. Returns
  /// false for any other op. `frame` is nil in a static initializer.
  private mutating func evaluateValue(_ op: Op, _ slots: inout [InterpValue], in frame: Frame?) throws -> Bool {
    switch op {
    case .integerLiteral(let dst, let value):
      slots[dst] = .int(value)
    case .floatLiteral(let dst, let value):
      slots[dst] = .float(value)
    case .stringLiteral(let dst, let bytes):
      let block = newBlock(.bytes(bytes), kind: "string literal")
      if let frame {
        traceMemory("alloc #\(block.id) string literal \(Tracer.format(block.value))", in: frame)
      }
      slots[dst] = .rawPointer(Pointer(address: Address(block), byteOffset: 0, type: nil))
    case .functionRef(let dst, let function):
      slots[dst] = .function(function)
    case .aggregate(let dst, let fields):
      slots[dst] = .aggregate(fields.map { slots[$0] })
    case .extract(let dst, let source, let field):
      guard case .aggregate(let fields) = slots[source], field < fields.count else {
        throw limitation("extract of field \(field) from \(slots[source])")
      }
      slots[dst] = fields[field]
    case .destructure(let results, let source):
      guard case .aggregate(let fields) = slots[source], fields.count == results.count else {
        let n = results.count
        throw limitation("destructure of \(slots[source]) into \(n) value\(n == 1 ? "" : "s")")
      }
      for (result, field) in zip(results, fields) {
        slots[result] = field
      }
    case .enumValue(let dst, let caseIndex, let payload):
      slots[dst] = .enumCase(caseIndex, payload.map { slots[$0] })
    case .uncheckedEnumData(let dst, let source, let caseIndex):
      guard case .enumCase(caseIndex, let payload?) = slots[source] else {
        throw limitation("payload of case \(caseIndex) taken from \(slots[source])")
      }
      slots[dst] = payload
    case .selectEnum(let dst, let source, let cases, let defaultResult):
      guard case .enumCase(let caseIndex, _) = slots[source] else {
        throw limitation("select_enum on \(slots[source])")
      }
      guard let result = cases[caseIndex] ?? defaultResult else {
        throw limitation("select_enum has no result for case \(caseIndex)")
      }
      slots[dst] = slots[result]
    case .builtin(let dst, let builtin, let arguments):
      integerOperands.removeAll(keepingCapacity: true)
      for argument in arguments {
        let operand = try integer(slots[argument])
        integerOperands.append(operand)
      }
      slots[dst] = try Builtins.evaluate(builtin, integerOperands)
    case .floatBuiltin(let dst, let builtin, let arguments):
      slots[dst] = try Floats.evaluate(builtin, slots, arguments)
    case .pointerToWord(let dst, let source):
      guard case .rawPointer(let p) = slots[source] else {
        throw limitation("ptrtoint of \(slots[source])")
      }
      slots[dst] = .pointerWord(p)
    case .wordToPointer(let dst, let source):
      guard case .pointerWord(let p) = slots[source] else {
        throw limitation("inttoptr of \(slots[source]), which was not made from a pointer")
      }
      slots[dst] = .rawPointer(p)
    case .sameMetatype(let dst, let lhs, let rhs):
      guard case .metatype(let a) = slots[lhs], case .metatype(let b) = slots[rhs] else {
        throw limitation("is_same_metatype of \(slots[lhs]) and \(slots[rhs])")
      }
      slots[dst] = .int(IntValue(a == b))
    case .bitCast(let dst, let source, let result):
      slots[dst] = try bitCast(slots[source], to: result)
    case .constant(let dst, let value):
      slots[dst] = value
    case .forward(let dst, let source):
      slots[dst] = slots[source]
    default:
      return false
    }
    return true
  }

  /// A bit cast of `value`: the result's tree, each leaf read from the
  /// operand's leaf that `BitCast` matched it with.
  private func bitCast(_ value: InterpValue, to result: BitCast) throws -> InterpValue {
    switch result {
    case .aggregate(let parts):
      return .aggregate(try parts.map { try bitCast(value, to: $0) })
    case .leaf(let path, let read, let type):
      var leaf = value
      for index in path {
        guard case .aggregate(let fields) = leaf, fields.indices.contains(index) else {
          throw limitation("bit cast of \(value), whose fields are not known")
        }
        leaf = fields[index]
      }
      switch (read, leaf) {
      case (.same, _):
        return leaf
      case (.asFloat(let width), .int(let integer)):
        return .float(FloatValue(bits: integer.bits, width: width))
      case (.asInteger(let width), .float(let float)):
        return .int(IntValue(bits: float.bits, width: width))
      default:
        // A pointer word read as a float, or a value the interpreter cannot
        // look into.
        throw limitation("bit cast of \(leaf) to \(type.printedName)")
      }
    }
  }

  /// Stops the run if memory for `type`, in the frame's generic context,
  /// would hold a C++ value whose copies, moves, and destroys run C++ code
  /// (`Decoder.cxxValue`). Cached per function, type and substitutions.
  private mutating func checkCxxValues(_ type: CanonicalType?, in frame: Frame) throws {
    guard let type else {
      return
    }
    let found = Self.frameType(type, in: frame, cache: &cxxValues) { lowered in
      Decoder.cxxValue(in: lowered, frame.code.function).map { CxxValue(value: $0, holder: lowered.canonicalType) }
    }
    if let found {
      let holds = found.value == found.holder ? "" : " (\(found.holder.printedName) holds one)"
      throw limitation("C++ code copies, moves, and destroys values of C++ type \(found.value.printedName), "
                       + "and the interpreter does not run C++ code\(holds)")
    }
  }

  /// What `compute` makes of `type` in the frame's generic context, lowered
  /// (maximally abstracted, if so asked), from `cache` if it holds the answer
  /// for the frame's function, type, and substitutions.
  private static func frameType<T>(_ type: CanonicalType, in frame: Frame, cache: inout [FrameTypeKey: T],
                                   maximallyAbstracted: Bool = false, _ compute: (SIL.`Type`) -> T) -> T {
    let key = FrameTypeKey(function: frame.code.function, type: type, substitutions: frame.substitutions)
    if let known = cache[key] {
      return known
    }
    let answer = compute(frame.substitute(type).loweredType(in: frame.code.function,
                                                            maximallyAbstracted: maximallyAbstracted))
    cache[key] = answer
    return answer
  }

  /// `type`, the type of a SIL value, in the frame's activation, as a lowered
  /// type. A substitution's replacement is a formal type (`Int.Type`, not
  /// `@thick Int.Type`), so the result is lowered again, as memory of an
  /// archetype's type holds it (maximally abstracted); lowering leaves a
  /// lowered type as it is.
  private mutating func substituteLowered(_ type: CanonicalType, in frame: Frame) -> CanonicalType {
    frame.substitutions.isEmpty
      ? type
      : Self.frameType(type, in: frame, cache: &loweredTypes, maximallyAbstracted: true) { $0.canonicalType }
  }

  /// The type that a destroy of the type `check` gives destroys, in the
  /// frame's generic context, if it is noncopyable there; nil for a type
  /// that is copyable there, which runs no deinit, so that nothing is read.
  private mutating func destroyedType(_ check: DeinitCheck?, in frame: Frame) -> SIL.`Type`? {
    switch check {
    case nil:
      return nil
    case .concrete(let type):
      return type
    case .generic(let type):
      return Self.frameType(type, in: frame, cache: &deinitTypes, { $0.isMoveOnly ? $0 : nil })
    }
  }

  /// What destroying the value that `value` reads, of the type `check`
  /// gives, has to do: call the deinits it runs, in the order compiled code
  /// runs them, all found before the first is called, since nothing a
  /// deinit does changes a value (`deinitCalls(destroying:...)`). Stops the
  /// run if the interpreter cannot run them. With `ownDeinitDropped`, a
  /// `drop_deinit` result's: its fields'.
  private mutating func valueDeinits(_ check: DeinitCheck?, destroying value: @autoclosure () throws -> InterpValue,
                                     in frame: Frame, ownDeinitDropped: Bool = false) throws -> [DeinitWork] {
    guard let whole = destroyedType(check, in: frame) else {
      return []
    }
    let calls = try deinitCalls(destroying: try value(), of: whole, in: frame.code.function,
                                DeinitSubject(whole: whole, releasingClosure: false),
                                ownDeinitDropped: ownDeinitDropped).get()
    return calls.reversed().map(DeinitWork.call)
  }

  /// What destroying the value that `value` reads at `address`, of the type
  /// `check` gives, has to do: the walk's first step (`destroyStep`), whose
  /// parts are walked from the memory when their turn comes (`nextDeinit`),
  /// as IRGen's destroy reaches each field, and reads an enum's case, only
  /// then. Stops the run if the interpreter cannot run what the first step
  /// runs.
  private mutating func memoryDeinits(_ check: DeinitCheck?, destroying value: @autoclosure () throws -> InterpValue,
                                      at address: Address, in frame: Frame) throws -> [DeinitWork] {
    guard let whole = destroyedType(check, in: frame) else {
      return []
    }
    let subject = DeinitSubject(whole: whole, releasingClosure: false)
    let step = try destroyStep(try value(), of: whole, at: address, in: frame.code.function, subject).get()
    return Self.work(after: step, at: address, whole: whole)
  }

  /// What destroying the memory at `address` has left to do after `step`,
  /// the next last: the deinit's call, or the parts, each at its place.
  private static func work(after step: DestroyStep, at address: Address, whole: SIL.`Type`) -> [DeinitWork] {
    switch step {
    case .call(let call):
      return [.call(call)]
    case .parts(let parts):
      return parts.reversed().map { .part(type: $0.type, address: address.appending($0.component), whole: whole) }
    }
  }

  /// What destroying `value`, of the noncopyable `type`, does first, in the
  /// order compiled code destroys it (at -Onone, through the type's value
  /// witness); or the stop if the interpreter cannot run what that runs.
  /// For the `subject` of releasing a closure's context that owns `value`,
  /// any deinit is a stop: the interpreter does not run what releasing a
  /// context runs yet (T5.2).
  ///
  /// The walk follows the value as the deinit devirtualizer
  /// (`Optimizer/Utilities/Devirtualization.swift`) follows the type: a
  /// struct or enum with a deinit calls it, whose body destroys the fields;
  /// one without destroys its fields in order, or the payload of the case
  /// the value holds, and a tuple its elements; a copyable type has no
  /// deinit to run, and neither has a closure, except what an on-stack one
  /// owns (`PendingRelease`). So destroying an `Optional` that holds `nil`
  /// runs none. A value the walk cannot take apart stops. With
  /// `ownDeinitDropped`, for a `drop_deinit` result, the walk starts at the
  /// fields, or the payload, of a type with a deinit. `location`, for a
  /// destroy of memory, is where `value` is, which the deinit gets in place
  /// (`DeinitTarget`).
  private func destroyStep(_ value: InterpValue, of type: SIL.`Type`, at location: Address?,
                           in function: Function, _ subject: DeinitSubject,
                           ownDeinitDropped: Bool = false) -> Result<DestroyStep, Trap> {
    guard type.isMoveOnly else {
      return .success(.parts([]))
    }
    if type.isLoweredFunction {
      if case .closure(let closure) = value, let pending = closure.pendingRelease {
        guard pending.isTaken else {
          return .failure(pending.stop)
        }
        // Only a call that leaves the closure (`@callee_guaranteed`) can come
        // before its destroy; compiled code's destroy then destroys again
        // what the call took, and runs the deinit a second time. (The
        // compiler's own at-most-once closures are `@callee_owned`: their
        // call consumes them.)
        return .failure(limitation("releasing a closure called at most once after a call took what it owns, "
                                   + "which compiled code destroys again"))
      }
      return .success(.parts([]))
    }
    if type.nominal?.hasClangNode == true {
      // An imported noncopyable type whose special members are trivial runs
      // none; a C++ value runs its destructor, which the interpreter cannot
      // see. (An allocation of a C++ value stops first, as cxx_values.test
      // checks; this stays for the allocations T5 adds, such as boxes.)
      return Decoder.cxxValue(in: type, function) == nil ? .success(.parts([])) : .failure(unknownDeinits(subject))
    }
    if type.isValueTypeWithDeinit && !ownDeinitDropped {
      let runs = type == subject.whole ? "its deinit" : "the deinit of \(type.canonicalType.printedName)"
      guard !subject.releasingClosure else {
        return .failure(limitation("\(subject.text) runs \(runs), which the interpreter does not run yet"))
      }
      guard let call = deinitCall(destroying: value, of: type, at: location) else {
        return .failure(limitation("\(subject.text) runs \(runs), whose SIL the module does not have"))
      }
      return .success(.call(call))
    }
    switch value {
    case .aggregate(let parts):
      // No fields for a resilient struct, whose fields are not all known.
      if let types = type.partTypes(in: function), types.count == parts.count {
        return .success(.parts(zip(parts, types).enumerated().map { index, part in
          (value: part.0, type: part.1, component: .field(index, count: parts.count))
        }))
      }
    case .enumCase(let caseIndex, let payload):
      // No cases for a type that is no enum, or a resilient enum; no case
      // for an index the enum lacks.
      if let enumCase = type.getEnumCases(in: function)?[caseIndex] {
        // A case without a payload, or with a copyable one, runs no deinit.
        guard let payloadType = enumCase.payload, payloadType.isMoveOnly else {
          return .success(.parts([]))
        }
        if let payload {
          return .success(.parts([(value: payload, type: payloadType, component: .payload(case: caseIndex))]))
        }
      }
    default:
      break
    }
    // A builtin array's elements, a resilient type's parts, or a value that
    // does not fit its type, such as uninitialized memory.
    return .failure(unknownDeinits(subject))
  }

  /// The deinits that destroying `value`, of the noncopyable `type`, runs,
  /// in the order compiled code runs them (`destroyStep`, part by part), or
  /// the first stop.
  private func deinitCalls(destroying value: InterpValue, of type: SIL.`Type`, in function: Function,
                           _ subject: DeinitSubject, ownDeinitDropped: Bool = false) -> Result<[DeinitCall], Trap> {
    switch destroyStep(value, of: type, at: nil, in: function, subject, ownDeinitDropped: ownDeinitDropped) {
    case .failure(let stop):
      return .failure(stop)
    case .success(.call(let call)):
      return .success([call])
    case .success(.parts(let parts)):
      var calls: [DeinitCall] = []
      for part in parts {
        switch deinitCalls(destroying: part.value, of: part.type, in: function, subject) {
        case .failure(let stop):
          return .failure(stop)
        case .success(let partCalls):
          calls += partCalls
        }
      }
      return .success(calls)
    }
  }

  /// The call of the deinit of `type`, a struct or enum that has one, that
  /// destroying `value` makes, as the deinit devirtualizer makes it: with the
  /// type's substitutions if the deinit is generic, and `self` in memory if
  /// the deinit takes it indirectly; in place, at `location`, for a destroy
  /// of memory. nil if the module has no body for it, such as a deinit of
  /// another module.
  private func deinitCall(destroying value: InterpValue, of type: SIL.`Type`, at location: Address?) -> DeinitCall? {
    guard let nominal = type.nominal, let function = host.deinitFunction(of: nominal),
          let selfIndex = function.selfArgumentIndex else {
      return nil
    }
    let loaded = !function.isDefinition
    if loaded && !host.loadBody(of: function) {
      return nil
    }
    return DeinitCall(function: function, target: location.map(DeinitTarget.memory) ?? .value(value),
                      substitutions: function.isGeneric ? type.canonicalType.contextSubstitutionMap : SubstitutionMap(),
                      takesSelfIndirectly: function.argumentConventions[selfIndex].isIndirect, loaded: loaded)
  }

  /// The stop for a destroy whose deinits the interpreter cannot tell.
  private func unknownDeinits(_ subject: DeinitSubject) -> Trap {
    limitation("the deinits that \(subject.text) runs are not known")
  }

  /// Takes from `work` the next deinit that a destroy in `frame` calls, or
  /// nil once none is left. A part of memory is read when its turn comes,
  /// and walked (`destroyStep`) from what it then holds, its own parts to be
  /// destroyed next; one the memory does not hold, such as a field never
  /// written, is a value that does not fit its type.
  private func nextDeinit(_ work: inout [DeinitWork], in frame: Frame) throws -> DeinitCall? {
    while let item = work.popLast() {
      switch item {
      case .call(let call):
        return call
      case .part(let type, let address, let whole):
        let step = try destroyStep(Memory.peek(address) ?? .uninitialized, of: type, at: address,
                                   in: frame.code.function, DeinitSubject(whole: whole, releasingClosure: false)).get()
        work += Self.work(after: step, at: address, whole: whole)
      }
    }
    return nil
  }

  /// Does what a destroy in `frame` has left to do, `work`, and then
  /// finishes it as `after` says: at once if no deinit is left to call;
  /// otherwise the next deinit's frame runs, and its return goes on with the
  /// rest (`Frame.Continuation.deinitCall`), the last's finishing the
  /// destroy and resuming `frame` after it. Returns whether a deinit's frame
  /// runs. (The trace shows the destroy before the calls:
  /// `Op.leavesInstruction`.)
  private mutating func runDeinits(_ work: [DeinitWork], after: AfterDeinits, in frame: Frame) throws -> Bool {
    var work = work
    guard let next = try nextDeinit(&work, in: frame) else {
      try finish(after, in: frame)
      return false
    }
    try callDeinit(next, then: work, after: after, from: frame)
    return true
  }

  /// Counts a step and pushes the frame of `call`, which `remaining` and
  /// then `after` follow, for a destroy in `frame`. `self` is passed as IRGen
  /// passes it (`DeinitTarget`); a stack allocation made for it, as the deinit
  /// devirtualizer's `alloc_stack`, is deallocated by the return.
  private mutating func callDeinit(_ call: DeinitCall, then remaining: [DeinitWork],
                                   after: AfterDeinits, from frame: Frame) throws {
    try countStep()
    var argument: MemoryBlock?
    let selfValue: InterpValue
    switch call.target {
    case .value(let value) where call.takesSelfIndirectly:
      let block = newBlock(value, kind: "stack allocation")
      traceMemory("alloc #\(block.id) stack for the deinit's self", in: frame)
      argument = block
      selfValue = .address(Address(block))
    case .value(let value):
      selfValue = value
    case .memory(let address) where call.takesSelfIndirectly:
      selfValue = .address(address)
    case .memory(let address):
      selfValue = try readMemory(address, in: frame)
      try takeMemory(address, in: frame)
    }
    flushMemoryEvents()  // The memory events come before the call.
    traceCall(call.function, [selfValue], CallResolution(body: call.loaded ? .loaded : .defined))
    try push(call.function, arguments: [selfValue], substitutions: call.substitutions,
             continuation: .deinitCall(remaining: remaining, argument: argument, after: after))
  }

  /// Finishes a destroy in `frame` once its deinits have run.
  private mutating func finish(_ after: AfterDeinits, in frame: Frame) throws {
    switch after {
    case .nothing:
      break
    case .uninitialize(let address):
      try Memory.write(address, .uninitialized)
      traceMemory("destroy \(Tracer.format(address))", in: frame)
    case .copy(let from, let to, let take):
      let value = try readMemory(from, in: frame)
      try writeMemory(value, to: to, in: frame)
      if take {
        try takeMemory(from, in: frame)
      }
    }
  }

  /// The runtime tag of an enum value, which compiled code's `getEnumTag`
  /// returns. IRGen numbers the cases (payload cases first, where an empty
  /// trivial payload or an unavailable case counts as no payload), so the
  /// host asks it rather than repeating its rules. (A SIL case index counts
  /// all cases in declaration order.)
  private mutating func enumTag(of source: InterpValue, type: CanonicalType, _ frame: Frame) throws -> InterpValue {
    var value = source
    if case .address(let a) = value { value = try Memory.read(a) }
    guard case .enumCase(let caseIndex, _) = value else {
      throw limitation("getEnumTag of \(value)")
    }
    let key = TypeQueryKey(site: ObjectIdentifier(frame.currentInstruction), substitutions: frame.substitutions,
                           caseIndex: caseIndex)
    let tag = try typeQuery(key,
                            else: "the runtime tag of case \(caseIndex) of \(frame.substitute(type).printedName) is not known") { host in
      host.enumTag(ofCase: caseIndex, in: frame.substitute(type).loweredType(in: frame.code.function))
    }
    return .int(IntValue(bits: UInt64(tag), width: 32))
  }

  /// The cached answer to a type query, or the host's answer cached, or a
  /// stop with `message` if the host has none.
  private mutating func typeQuery(_ key: TypeQueryKey, else message: @autoclosure () -> String,
                                  _ answer: (Host) -> Int?) throws -> Int {
    if let known = typeQueries[key] {
      return known
    }
    guard let value = answer(host) else {
      // stop-coverage: passes on the message of a typeQuery call, each listed at its own site
      throw limitation(message())
    }
    typeQueries[key] = value
    return value
  }

  /// Checks a dynamic access against the open ones, as `swift_beginAccess`
  /// does: two accesses to the same address conflict unless both read.
  private mutating func beginAccess(to address: Address, modify: Bool, tracked: Bool, frame: Frame,
                                    slot: Slot) throws {
    let start = address.start
    for open in openAccesses where open.start == start && (open.modify || modify) {
      // The runtime's message, with the interpreter's name for the address.
      // The runtime then calls abort().
      throw programAbort("Simultaneous accesses to \(Tracer.format(address)), but modification requires "
                         + "exclusive access")
    }
    if tracked {
      openAccesses.append(OpenAccess(start: start, modify: modify, frame: frame, slot: slot))
    }
  }

  /// Continues `frame` at `block`, whose single argument, if it has one,
  /// receives `argument` (the result of a `try_apply`, or its error, or a
  /// `switch_enum` payload).
  private mutating func enter(block: Int, argument: InterpValue?, in frame: Frame) {
    let parameters = frame.code.blockArguments[block]
    if let argument, parameters.count == 1 {
      frame.slots[parameters[0]] = argument
    }
    jump(to: block, in: frame)
  }

  /// Takes a branch. Block arguments are a parallel copy: every source slot is
  /// read before any target slot is written, through a copy of the values
  /// where a source is a target.
  private mutating func enter(_ edge: Edge, in frame: Frame) {
    let targets = frame.code.blockArguments[edge.block]
    if edge.overlapsTarget {
      let values = edge.arguments.map { frame.slots[$0] }
      for (slot, value) in zip(targets, values) {
        frame.slots[slot] = value
      }
    } else {
      for (slot, source) in zip(targets, edge.arguments) {
        frame.slots[slot] = frame.slots[source]
      }
    }
    jump(to: edge.block, in: frame)
  }

  private mutating func jump(to block: Int, in frame: Frame) {
    frame.block = block
    frame.index = 0
    traceBlockEntry(frame)
  }

  // MARK: - Calls

  /// `call` of the values in the caller's slots `callee` and `arguments`.
  private mutating func call(slots callee: Slot, _ arguments: [Slot], site: Instruction,
                             _ siteSubstitutions: SubstitutionMap, _ caller: Frame,
                             continuation: Frame.Continuation) throws -> InterpValue? {
    try call(caller.slots[callee], arguments.map { caller.slots[$0] }, site: site, siteSubstitutions, caller,
             continuation: continuation)
  }

  /// Counts a step and calls `callee` with `arguments`, for the instruction
  /// `site` in `caller` (`builtin "once"` passes values of its own, not
  /// read from slots). Returns the result if a shim answered the call;
  /// returns nil if it pushed a frame, which continues as `continuation`
  /// says.
  private mutating func call(_ callee: InterpValue, _ arguments: [InterpValue], site: Instruction,
                             _ siteSubstitutions: SubstitutionMap, _ caller: Frame,
                             continuation: Frame.Continuation) throws -> InterpValue? {
    try countStep()
    let substitutions = substitute(siteSubstitutions, at: site, in: caller)
    var arguments = arguments
    var target = callee
    var targetSite = site
    var targetSubstitutions = substitutions
    var resolution = CallResolution()
    if case .closure(let closure) = callee {
      // A call takes the consumed captures of an on-stack closure.
      closure.pendingRelease?.isTaken = true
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
      let key = WitnessSubstitutionsKey(site: ObjectIdentifier(targetSite), witness: f, conformance: conformance,
                                        original: targetSubstitutions)
      if let known = witnessSubstitutions[key] {
        calleeSubstitutions = known
      } else {
        // The witness's substitutions come from the apply that calls it. (A
        // site the cache holds passed this check.)
        guard targetSite is any ApplySite else {
          throw limitation("call of witness method \(Tracer.name(of: f)) by \(targetSite.kindName), which is not an apply")
        }
        calleeSubstitutions = host.witnessSubstitutions(
          applySite: targetSite, witness: f, conformance: conformance, original: targetSubstitutions)
        witnessSubstitutions[key] = calleeSubstitutions
      }
    default:
      throw limitation("call of a callee that is not a function: \(callee)")
    }
    // A shim answers for a function the module does not define itself, even
    // one with a body: some shimmed functions are emitted into the client
    // (`@export(implementation)`, linked with shared linkage), and their
    // bodies need what the interpreter does not have yet, such as printing
    // an error. A body the module defines runs, as a native build links it.
    if let shim = shim(for: function) {
      resolution.body = .shim
      traceCall(function, arguments, resolution)
      let result = try shim.call(&self, arguments, from: caller.code.function)
      if tracer.level >= .calls {
        emit("return \(Tracer.name(of: function)) = \(Tracer.format(result))", depth: frames.count - 1)
      }
      return result
    }
    if !function.isDefinition {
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

  private mutating func resume(_ token: InterpValue, _ continuation: Frame.Continuation) throws {
    guard case .coroutine(let coroutine) = token else {
      throw limitation("end of a coroutine whose token is \(token)")
    }
    guard let frame = coroutine.frame else {
      throw limitation("end of a coroutine that has already ended")
    }
    // At the limit, the token still holds the frame, for `releaseFrames`.
    try checkFrameLimit()
    coroutine.frame = nil
    let unwinding = if case .coroutineAborted = continuation { true } else { false }
    frame.continuation = continuation
    traceEvent(unwinding ? .unwound : .resumed, of: frame,
               (unwinding ? "abort " : "resume ") + Tracer.name(of: frame.code.function), depth: frames.count - 1)
    frames.append(frame)
    jump(to: unwinding ? coroutine.unwindBlock : coroutine.resumeBlock, in: frame)
  }

  private mutating func push(_ function: Function, arguments: [InterpValue],
                             substitutions: SubstitutionMap, continuation: Frame.Continuation) throws {
    try checkFrameLimit()
    guard function.isDefinition else {
      // stop-coverage: unreachable: call loads a body before it pushes a frame, and the pass checks main
      throw limitation("@\(function.name) has no body")
    }
    let code: DecodedFunction
    if let existing = decoded[function] {
      code = existing
    } else {
      code = try Decoder.decode(function, assertConfiguration: assertConfiguration,
                                checksAtRunTime: { host.checksAtRunTime($0) })
      decoded[function] = code
    }
    if code.blockArguments[0].count != arguments.count {
      throw limitation("@\(function.name) takes \(code.blockArguments[0].count) arguments, called with \(arguments.count)")
    }
    if frameValues + code.slotCount > limits.frameValues {
      throw limitation("frames hold more than \(limits.frameValues) values", category: .limit)
    }
    frameValues += code.slotCount
    let frame = Frame(code: code, arguments: arguments, substitutions: substitutions,
                      continuation: continuation)
    if tracer.hasFilter {
      frame.traced = (frames.last?.traced ?? false) || tracer.isNamed(function)
    }
    frames.append(frame)
    traceBlockEntry(frame)
  }

  /// Counts a step, or stops if the run has taken `limits.steps`; a step
  /// refused is not counted, so `stepCount` is the limit at that stop.
  private mutating func countStep() throws {
    guard steps < limits.steps else {
      throw limitation("step limit of \(limits.steps) reached", category: .limit)
    }
    steps += 1
  }

  /// The frame that continues after the innermost one returned, threw,
  /// unwound, or yielded and was taken off the stack: the caller its
  /// continuation names.
  private func callerFrame() throws -> Frame {
    guard let caller = frames.last else {
      // stop-coverage: unreachable: only an entry frame has no caller, and its return ends the run
      throw limitation("no caller to continue after the frame that ended")
    }
    return caller
  }

  /// Pops the innermost frame, which has finished: it returned, threw, or
  /// unwound. (A frame that yields stays unfinished.)
  private mutating func popFinishedFrame() {
    let frame = frames.removeLast()
    frameValues -= frame.code.slotCount
  }

  private func checkFrameLimit() throws {
    if frames.count >= limits.frames {
      throw limitation("frame limit of \(limits.frames) reached", category: .limit)
    }
  }

  /// The shim that answers for `function`, if the module does not define it
  /// (see `call`). Loading a body does not change the answer: only a
  /// function without a shim is loaded.
  private mutating func shim(for function: Function) -> Shim? {
    if let known = shims[function] {
      return known
    }
    let definedHere = function.isDefinition && !function.wasDeserializedCanonical
                      && function.linkage != .shared
    let shim = definedHere ? nil : Shim(function)
    shims[function] = .some(shim)
    return shim
  }

  // MARK: - Dispatch, globals, builtins

  /// The witness for `member` in `conformance`, after substituting the
  /// conformance with the frame's generic arguments.
  private mutating func witness(of member: DeclRef, in conformance: Conformance, _ frame: Frame) throws -> InterpValue {
    let key = SiteKey(site: ObjectIdentifier(frame.currentInstruction), substitutions: frame.substitutions)
    if let known = witnesses[key] {
      return known
    }
    let found = try lookUpWitness(of: member, in: frame.substitute(conformance))
    witnesses[key] = found
    return found
  }

  /// `map`, of the call or closure at `site`, with `frame`'s generic
  /// arguments substituted; cached, since substituting asks the AST.
  private mutating func substitute(_ map: SubstitutionMap, at site: Instruction, in frame: Frame) -> SubstitutionMap {
    if frame.substitutions.isEmpty || map.isEmpty {
      return map
    }
    let key = SiteKey(site: ObjectIdentifier(site), substitutions: frame.substitutions)
    if let known = substitutedMaps[key] {
      return known
    }
    let substituted = map.substitute(with: frame.substitutions)
    substitutedMaps[key] = substituted
    return substituted
  }

  /// `type` in `frame`'s activation; cached, since substituting asks the AST.
  private mutating func substitute(_ type: CanonicalType, in frame: Frame) -> CanonicalType {
    if frame.substitutions.isEmpty {
      return type
    }
    let key = FrameTypeKey(function: frame.code.function, type: type, substitutions: frame.substitutions)
    if let known = substitutedTypes[key] {
      return known
    }
    let substituted = frame.substitute(type)
    substitutedTypes[key] = substituted
    return substituted
  }

  private func lookUpWitness(of member: DeclRef, in concrete: Conformance) throws -> InterpValue {
    guard concrete.isConcrete else {
      throw limitation("witness_method on an abstract conformance: \(Tracer.describe(concrete))")
    }
    // Witness tables belong to root conformances; a specialized conformance
    // such as `Range<Int>: Collection` keeps its substitutions for the call.
    // A table the module has only as a declaration has no entries to look in.
    guard let table = host.loadWitnessTable(for: concrete.rootConformance), table.isDefinition else {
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
  /// static initializer on first access. A lazy global's once token
  /// (`onceToken`, which the decoder decides), which nothing allocates,
  /// starts as zero, as native memory does.
  private mutating func storage(of global: GlobalVariable, onceToken: Bool) throws -> MemoryBlock {
    if let block = globals[global] { return block }
    let value: InterpValue
    if let initializer = Decoder.decodeInitializer(of: global, assertConfiguration: assertConfiguration) {
      var slots = [InterpValue](repeating: .uninitialized, count: initializer.slotCount)
      for op in initializer.ops {
        // The stop is at the instruction that reads the global, so it is
        // the decoder's, whatever the initializer's op is about.
        if case .unsupported(let what, _) = op {
          throw limitation("static initializer of @\(global.name): \(what)", category: .decoder)
        }
        let evaluated: Bool
        do {
          evaluated = try evaluateValue(op, &slots, in: nil)
        } catch let reason as any StopReason where reason.kind == .limitation {
          throw limitation("static initializer of @\(global.name): \(reason.message)", category: .decoder)
        }
        guard evaluated else {
          throw limitation("static initializer of @\(global.name): instruction not implemented", category: .decoder)
        }
      }
      value = slots[initializer.result]
    } else if onceToken {
      value = .int(IntValue(signed: OnceToken.notRun, width: global.type.canonicalType.builtinIntegerWidth))
    } else {
      throw limitation("global @\(global.name) accessed before it is allocated", category: .memory)
    }
    let block = newBlock(value, kind: "global @\(global.name)")
    if let frame = frames.last {
      traceMemory("alloc #\(block.id) global @\(global.name) = \(Tracer.format(block.value))", in: frame)
    }
    globals[global] = block
    return block
  }

  /// The address of the token of a `builtin "once"`: a pointer that
  /// `address_to_pointer` made from the address of a `Builtin.Word`.
  private func onceToken(_ value: InterpValue) throws -> Address {
    guard case .rawPointer(let p) = value, p.byteOffset == 0, p.type?.isBuiltinWord == true else {
      throw limitation("builtin \"once\" of \(value), which is not a pointer to a Builtin.Word")
    }
    return p.address
  }

  /// The value of the once token at `address`, one of `OnceToken`'s.
  private func onceState(at address: Address) throws -> IntValue {
    let value = try Memory.read(address)
    guard case .int(let state) = value, OnceToken.isState(state.signed) else {
      throw limitation("builtin \"once\" of a token that holds \(value), which no once wrote")
    }
    return state
  }

  /// Writes `state`, one of `OnceToken`'s, to the once token at `address`.
  private mutating func setOnceToken(_ address: Address, to state: Int64, width: Int, in frame: Frame) throws {
    try writeMemory(.int(IntValue(signed: state, width: width)), to: address, in: frame)
  }

  /// Writes `value` at `address`, and traces the write.
  private mutating func writeMemory(_ value: InterpValue, to address: Address, in frame: Frame) throws {
    try Memory.write(address, value)
    traceMemory("write \(Tracer.format(address)) = \(Tracer.format(value))", in: frame)
  }

  /// Reads the value at `address`, and traces the read.
  private mutating func readMemory(_ address: Address, in frame: Frame) throws -> InterpValue {
    let value = try Memory.read(address)
    traceMemory("read \(Tracer.format(address)) = \(Tracer.format(value))", in: frame)
    return value
  }

  /// Leaves the memory at `address` uninitialized after a take of its
  /// value, and traces the take.
  private mutating func takeMemory(_ address: Address, in frame: Frame) throws {
    try Memory.write(address, .uninitialized)
    traceMemory("take \(Tracer.format(address))", in: frame)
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
    Trap(kind: .trap, category: .program, message: message)
  }

  func programAbort(_ message: String) -> Trap {
    Trap(kind: .abort, category: .program, message: message)
  }

  /// A stop at an operation whose result is undefined (`StopKind.undefined`).
  func undefinedResult(_ message: String) -> Trap {
    Trap(kind: .undefined, category: .operation, message: message)
  }

  func limitation(_ message: String, category: StopCategory = .run) -> Trap {
    Trap(kind: .limitation, category: category, message: message)
  }

  /// The answer to an OS version query for its version arguments, made in
  /// `function`, from `InterpreterHost.isAvailable(_:versions:)`, which
  /// answers for the deployment target. A query above it is answered by the
  /// OS a native run runs on, so in the program's own code it stops; in a
  /// library function, such as the standard library's check before it
  /// reports a typed throw, it keeps the deployment target's answer, false
  /// (`Roadmap.md` decision 12).
  mutating func osVersionAtLeast(_ query: OSVersionQuery, _ arguments: some Collection<InterpValue>,
                                 madeIn function: Function) throws -> Bool {
    guard arguments.count == query.argumentCount else {
      throw limitation("OS version query with \(arguments.count) arguments")
    }
    // Each part as the `Int32` that compiler-rt's check gets: the standard
    // library truncates its `Builtin.Word` parts to `Int32`, and
    // `targetOSVersionAtLeast` takes `Builtin.Int32` ones.
    let versions = try arguments.map { Int(Int32(truncatingIfNeeded: try integer($0).bits)) }
    let key = OSVersionKey(query: query, versions: versions)
    let answer: OSVersionAnswer
    if let known = osVersionAnswers[key] {
      answer = known
    } else {
      answer = host.isAvailable(query, versions: versions)
      osVersionAnswers[key] = answer
    }
    func shown() -> String {
      stride(from: 0, to: versions.count, by: 3).map {
        versions[$0 ..< $0 + 3].map { String($0) }.joined(separator: ".")
      }.joined(separator: " or ")
    }
    switch answer {
    case .atLeast(true):
      return true
    case .atLeast(false):
      guard isLibraryCode(function) else {
        throw limitation("OS version query of \(shown()), above the deployment target, which the OS the program runs on answers")
      }
      return false
    case .unversioned:
      return false
    case .truncated:
      throw limitation("OS version query of \(shown()), whose parts the runtime may truncate")
    case .notApplicable:
      throw limitation("OS version query that does not apply to the target")
    }
  }

  /// Whether `function` is a library's code rather than the program's own,
  /// for OS version queries: deserialized from a module, as the standard
  /// library's bodies are, or a back-deployment thunk, which the compiler
  /// emits into the program for a library function and which picks the
  /// library's own copy of the function where the OS lacks it.
  private func isLibraryCode(_ function: Function) -> Bool {
    function.wasDeserializedCanonical || function.thunkKind == .backDeployedThunk
  }

  mutating func write(byte: UInt8) throws {
    pendingOutput.append(byte)
    outputEndsLine = byte == UInt8(ascii: "\n")
    if outputEndsLine || pendingOutput.count >= Engine.outputChunk {
      try flushOutput()
    }
    if tracer.level >= .calls {
      emit("out \(Tracer.quoted([byte]))", depth: frames.count - 1)
    }
  }

  /// Gives the host the output it does not have yet. Output it cannot write
  /// stops the run: what the program would do then depends on its
  /// buffering and on how it treats a failed write.
  private mutating func flushOutput() throws {
    if pendingOutput.isEmpty { return }
    let failure = host.write(output: pendingOutput)
    pendingOutput.removeAll(keepingCapacity: true)
    if let failure {
      throw limitation("the program's output cannot be written: \(failure)")
    }
  }

  // MARK: - Tracing

  private mutating func newBlock(_ value: InterpValue = .uninitialized, kind: String) -> MemoryBlock {
    blockCount += 1
    return MemoryBlock(value, kind: kind, id: blockCount, releaser: releaser)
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
    if level(in: frame) >= .blocks {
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
    emit(frame.code.text(of: inst) + values, depth: frames.count - 1)
    flushMemoryEvents()
  }

  private mutating func traceMemory(_ text: @autoclosure () -> String, in frame: Frame) {
    if level(in: frame) >= .memory {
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

/// A tracked dynamic access: where its address starts (`Address.start`), its
/// kind, and the `begin_access` (frame and result slot) whose `end_access`
/// ends it.
private struct OpenAccess {
  let start: Address
  let modify: Bool
  let frame: Frame
  let slot: Slot
}

/// A type in one function, with the generic arguments of one activation.
private struct FrameTypeKey: Hashable {
  let function: Function
  let type: CanonicalType
  let substitutions: SubstitutionMap
}

/// The C++ type of a value that memory of type `holder` would hold
/// (`Decoder.cxxValue`).
private struct CxxValue {
  let value: CanonicalType
  let holder: CanonicalType
}

/// A deinit that destroying a value runs (`Engine.deinitStop`): the type's
/// deinit, called as compiled code calls it, with the destroyed value as
/// `self` and the type's substitutions.
struct DeinitCall {
  let function: Function
  let target: DeinitTarget
  let substitutions: SubstitutionMap
  /// Whether the deinit takes `self` in memory (`@in`), as a deinit of an
  /// address-only type does.
  let takesSelfIndirectly: Bool
  /// Whether its body was loaded from its module, for the trace.
  let loaded: Bool
}

/// What a deinit destroys, which it gets as `self` as IRGen passes it
/// (`Engine.callDeinit`).
enum DeinitTarget {
  /// A value that a destroy of a value destroys (`destroy_value`, the old
  /// value of `store [assign]`): passed itself, or in a new stack allocation
  /// if the deinit takes `self` indirectly (`tryEmitConsumeUsingDeinit`).
  case value(InterpValue)
  /// The memory a destroy of memory (`destroy_addr`, an assigning
  /// `copy_addr`) destroys a value in: passed in place if the deinit takes
  /// `self` indirectly, or its value taken from there when the deinit is
  /// called (`tryEmitDestroyUsingDeinit`).
  case memory(Address)
}

/// What a destroy has left to do before it finishes (`Engine.runDeinits`),
/// kept the next last.
enum DeinitWork {
  /// A deinit to call.
  case call(DeinitCall)
  /// A part of the memory that a destroy of memory destroys, of `type`, at
  /// `address`, walked when its turn comes (`Engine.nextDeinit`), so that
  /// what an earlier deinit wrote there is destroyed as the memory then
  /// holds it: IRGen's destroy reaches each field, and reads an enum's case,
  /// only then. `whole` is the type the destroy destroys, for the messages.
  case part(type: SIL.`Type`, address: Address, whole: SIL.`Type`)
}

/// What destroying a value does first (`Engine.destroyStep`).
private enum DestroyStep {
  /// Calls a deinit, whose body destroys the rest.
  case call(DeinitCall)
  /// Destroys these parts, in order: none for a type that runs no deinit;
  /// the fields of a struct without a deinit of its own, a tuple's elements,
  /// or the payload of the case an enum holds, each with the path component
  /// that leads to it in memory.
  case parts([(value: InterpValue, type: SIL.`Type`, component: PathComponent)])
}

/// What a destroy does once its deinits have run (`Engine.runDeinits`).
enum AfterDeinits {
  case nothing
  /// `destroy_addr`'s: the memory is uninitialized.
  case uninitialize(Address)
  /// An assigning `copy_addr`'s: the copy, into the memory whose old value
  /// the deinits destroyed in place.
  case copy(from: Address, to: Address, take: Bool)
}

/// What the deinit walk's messages say runs the deinits: destroying the
/// value of type `whole`, or releasing a closure that owns it.
private struct DeinitSubject {
  let whole: SIL.`Type`
  let releasingClosure: Bool

  var text: String {
    let name = whole.canonicalType.printedName
    return releasingClosure ? "releasing a closure that owns \(name)" : "destroying \(name)"
  }
}

/// A layout or enum-tag query at one instruction, in one activation's generic
/// arguments (and for an enum tag, of one case).
private struct TypeQueryKey: Hashable {
  let site: ObjectIdentifier
  let substitutions: SubstitutionMap
  var caseIndex = 0
}

/// An instruction in one activation's generic arguments, which decide what
/// substituting at the instruction gives.
private struct SiteKey: Hashable {
  let site: ObjectIdentifier
  let substitutions: SubstitutionMap
}

private struct OSVersionKey: Hashable {
  let query: OSVersionQuery
  let versions: [Int]
}

private struct WitnessSubstitutionsKey: Hashable {
  let site: ObjectIdentifier
  let witness: Function
  let conformance: Conformance
  let original: SubstitutionMap
}
