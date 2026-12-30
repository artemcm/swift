//===--- EngineDestroys.swift - Destroys and the deinits they run ---------===//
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

extension Engine {
  /// The type that a destroy of the type `check` gives destroys, in the
  /// frame's generic context, if it is noncopyable there; nil for a type
  /// that is copyable there, which runs no deinit, so that nothing is read.
  mutating func destroyedType(_ check: DeinitCheck?, in frame: Frame) -> SIL.`Type`? {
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
  mutating func valueDeinits(_ check: DeinitCheck?, destroying value: @autoclosure () throws -> InterpValue,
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
  mutating func memoryDeinits(_ check: DeinitCheck?, destroying value: @autoclosure () throws -> InterpValue,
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
  func deinitCalls(destroying value: InterpValue, of type: SIL.`Type`, in function: Function,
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
  mutating func runDeinits(_ work: [DeinitWork], after: AfterDeinits, in frame: Frame) throws -> Bool {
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
struct DeinitSubject {
  let whole: SIL.`Type`
  let releasingClosure: Bool

  var text: String {
    let name = whole.canonicalType.printedName
    return releasingClosure ? "releasing a closure that owns \(name)" : "destroying \(name)"
  }
}
