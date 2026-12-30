//===--- EngineCalls.swift - Calls, returns, and frames -------------------===//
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

extension Engine {
  /// Continues `frame` at `block`, whose single argument, if it has one,
  /// receives `argument` (the result of a `try_apply`, or its error, or a
  /// `switch_enum` payload).
  mutating func enter(block: Int, argument: InterpValue?, in frame: Frame) {
    let parameters = frame.code.blockArguments[block]
    if let argument, parameters.count == 1 {
      frame.slots[parameters[0]] = argument
    }
    jump(to: block, in: frame)
  }

  /// Takes a branch. Block arguments are a parallel copy: every source slot is
  /// read before any target slot is written, through a copy of the values
  /// where a source is a target.
  mutating func enter(_ edge: Edge, in frame: Frame) {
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

  mutating func jump(to block: Int, in frame: Frame) {
    frame.block = block
    frame.index = 0
    traceBlockEntry(frame)
  }

  /// `call` of the values in the caller's slots `callee` and `arguments`.
  mutating func call(slots callee: Slot, _ arguments: [Slot], site: Instruction,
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
  mutating func call(_ callee: InterpValue, _ arguments: [InterpValue], site: Instruction,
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

  mutating func resume(_ token: InterpValue, _ continuation: Frame.Continuation) throws {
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

  mutating func push(_ function: Function, arguments: [InterpValue],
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
  mutating func countStep() throws {
    guard steps < limits.steps else {
      throw limitation("step limit of \(limits.steps) reached", category: .limit)
    }
    steps += 1
  }

  /// The frame that continues after the innermost one returned, threw,
  /// unwound, or yielded and was taken off the stack: the caller its
  /// continuation names.
  func callerFrame() throws -> Frame {
    guard let caller = frames.last else {
      // stop-coverage: unreachable: only an entry frame has no caller, and its return ends the run
      throw limitation("no caller to continue after the frame that ended")
    }
    return caller
  }

  /// Pops the innermost frame, which has finished: it returned, threw, or
  /// unwound. (A frame that yields stays unfinished.)
  mutating func popFinishedFrame() {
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
}
