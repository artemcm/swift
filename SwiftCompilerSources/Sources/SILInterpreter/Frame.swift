//===--- Frame.swift - One activation of an interpreted function ----------===//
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
