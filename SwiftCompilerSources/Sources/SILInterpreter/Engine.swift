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
  var decoded: [Function: DecodedFunction] = [:]
  var frames: [Frame] = []
  var globals: [GlobalVariable: MemoryBlock] = [:]
  var steps = 0
  let limits: Limits
  let assertConfiguration: Int
  var tracer: Tracer
  var blockCount = 0
  /// Releases blocks one at a time, however long a chain of them is.
  let releaser = BlockReleaser()
  /// The open dynamic accesses that are tracked, innermost last.
  var openAccesses: [OpenAccess] = []
  /// `witness_method` results, per instruction and generic arguments of the
  /// activation, so that a known one substitutes nothing.
  var witnesses: [SiteKey: InterpValue] = [:]
  /// The substitutions of calls and closures in generic activations, per
  /// instruction and generic arguments of the activation.
  var substitutedMaps: [SiteKey: SubstitutionMap] = [:]
  /// The types of `metatype` and `unchecked_addr_cast` in generic
  /// activations, per function, type and substitutions.
  var substitutedTypes: [FrameTypeKey: CanonicalType] = [:]
  /// The substitutions of calls through a witness.
  var witnessSubstitutions: [WitnessSubstitutionsKey: SubstitutionMap] = [:]
  /// `sizeof`, `strideof` and `alignof` results and runtime enum tags, per
  /// instruction and generic arguments of the activation (and case, for a
  /// tag).
  var typeQueries: [TypeQueryKey: Int] = [:]
  /// The answers to OS version queries, per query and version.
  var osVersionAnswers: [OSVersionKey: OSVersionAnswer] = [:]
  /// The operands of the integer builtin being evaluated, in an array kept
  /// for them, so that evaluating one allocates none.
  private var integerOperands: [IntValue] = []
  /// The generic types destroys check for deinits, lowered in an
  /// activation, per function, type and substitutions; nil where the type
  /// is copyable, which runs no deinit. Cached since a generic
  /// `T: ~Copyable` mostly stands for a copyable type.
  var deinitTypes: [FrameTypeKey: SIL.`Type`?] = [:]
  /// The C++ values that allocations would hold, per function, type and
  /// substitutions (`checkCxxValues`).
  var cxxValues: [FrameTypeKey: CxxValue?] = [:]
  /// The lowered types of SIL values in generic activations
  /// (`substituteLowered`), per function, type and substitutions.
  var loweredTypes: [FrameTypeKey: CanonicalType] = [:]
  /// Whether a shim answers for a function the module does not define.
  var shims: [Function: Shim?] = [:]
  /// Bytes the program wrote through `putchar` that the host does not have
  /// yet. The host gets them at each newline, and whenever `outputChunk` of
  /// them wait, as C writes a line-buffered stream, so the output appears
  /// while the program runs and the compiler holds little of it.
  private var pendingOutput: [UInt8] = []
  private static var outputChunk: Int { 4096 }
  /// Whether the program's output is empty or ends with a newline.
  public private(set) var outputEndsLine = true
  /// The slots of the unfinished frames (`Limits.frameValues`).
  var frameValues = 0
  /// Last, so the fields before it keep fixed offsets in unspecialized code.
  let host: Host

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
  mutating func evaluateValue(_ op: Op, _ slots: inout [InterpValue], in frame: Frame?) throws -> Bool {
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

  // MARK: - Helpers

  func integer(_ value: InterpValue) throws -> IntValue {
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
}
