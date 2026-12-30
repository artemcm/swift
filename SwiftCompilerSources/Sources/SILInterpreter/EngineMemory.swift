//===--- EngineMemory.swift - Memory, globals, and once tokens ------------===//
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

/// The values of a once token, the `Builtin.Word` that `builtin "once"`
/// takes: zero, as native memory starts, until the builtin calls its
/// initializer; `running` while the initializer runs; and `done`, all ones,
/// as `dispatch_once` marks a predicate it has run.
enum OnceToken {
  static let notRun: Int64 = 0
  static let running: Int64 = 1
  static let done: Int64 = -1

  /// Whether `value` is one of the states.
  static func isState(_ value: Int64) -> Bool { value == notRun || value == running || value == done }
}

extension Engine {
  /// Checks a dynamic access against the open ones, as `swift_beginAccess`
  /// does: two accesses to the same address conflict unless both read.
  mutating func beginAccess(to address: Address, modify: Bool, tracked: Bool, frame: Frame,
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

  /// A global's storage: created by `alloc_global`, or from the global's
  /// static initializer on first access. A lazy global's once token
  /// (`onceToken`, which the decoder decides), which nothing allocates,
  /// starts as zero, as native memory does.
  mutating func storage(of global: GlobalVariable, onceToken: Bool) throws -> MemoryBlock {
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
  func onceToken(_ value: InterpValue) throws -> Address {
    guard case .rawPointer(let p) = value, p.byteOffset == 0, p.type?.isBuiltinWord == true else {
      throw limitation("builtin \"once\" of \(value), which is not a pointer to a Builtin.Word")
    }
    return p.address
  }

  /// The value of the once token at `address`, one of `OnceToken`'s.
  func onceState(at address: Address) throws -> IntValue {
    let value = try Memory.read(address)
    guard case .int(let state) = value, OnceToken.isState(state.signed) else {
      throw limitation("builtin \"once\" of a token that holds \(value), which no once wrote")
    }
    return state
  }

  /// Writes `state`, one of `OnceToken`'s, to the once token at `address`.
  mutating func setOnceToken(_ address: Address, to state: Int64, width: Int, in frame: Frame) throws {
    try writeMemory(.int(IntValue(signed: state, width: width)), to: address, in: frame)
  }

  /// Writes `value` at `address`, and traces the write.
  mutating func writeMemory(_ value: InterpValue, to address: Address, in frame: Frame) throws {
    try Memory.write(address, value)
    traceMemory("write \(Tracer.format(address)) = \(Tracer.format(value))", in: frame)
  }

  /// Reads the value at `address`, and traces the read.
  mutating func readMemory(_ address: Address, in frame: Frame) throws -> InterpValue {
    let value = try Memory.read(address)
    traceMemory("read \(Tracer.format(address)) = \(Tracer.format(value))", in: frame)
    return value
  }

  /// Leaves the memory at `address` uninitialized after a take of its
  /// value, and traces the take.
  mutating func takeMemory(_ address: Address, in frame: Frame) throws {
    try Memory.write(address, .uninitialized)
    traceMemory("take \(Tracer.format(address))", in: frame)
  }

  mutating func newBlock(_ value: InterpValue = .uninitialized, kind: String) -> MemoryBlock {
    blockCount += 1
    return MemoryBlock(value, kind: kind, id: blockCount, releaser: releaser)
  }
}

/// A tracked dynamic access: where its address starts (`Address.start`), its
/// kind, and the `begin_access` (frame and result slot) whose `end_access`
/// ends it.
struct OpenAccess {
  let start: Address
  let modify: Bool
  let frame: Frame
  let slot: Slot
}
