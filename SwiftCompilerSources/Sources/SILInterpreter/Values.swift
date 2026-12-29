//===--- Values.swift - Values and memory of the SIL interpreter ----------===//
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

/// A builtin integer of 1 to 64 bits, stored zero-extended in `bits`.
///
/// Width 0 marks a `Builtin.IntLiteral` whose value fits in 64 signed bits.
struct IntValue: Equatable, CustomStringConvertible {
  let bits: UInt64
  let width: Int

  init(bits: UInt64, width: Int) {
    self.width = width
    self.bits = width == 0 || width >= 64 ? bits : bits & ((1 << UInt64(width)) - 1)
  }

  init(signed value: Int64, width: Int) {
    self.init(bits: UInt64(bitPattern: value), width: width)
  }

  init(_ flag: Bool) {
    self.init(bits: flag ? 1 : 0, width: 1)
  }

  /// The value read as a two's complement integer of `width` bits.
  var signed: Int64 {
    if width == 0 || width >= 64 { return Int64(bitPattern: bits) }
    let shift = UInt64(64 - width)
    return Int64(bitPattern: bits << shift) >> Int64(shift)
  }

  var unsigned: UInt64 { bits }

  var isTrue: Bool { bits != 0 }

  /// The literal width 0 reads as 64 bits for arithmetic.
  var effectiveWidth: Int { width == 0 ? 64 : width }

  var description: String { "\(signed) : Int\(width == 0 ? "Literal" : String(width))" }
}

/// One block of interpreter memory: a stack allocation, a global, or the
/// bytes of a string literal.
///
/// Memory is typed and path-based (Interpreter/InterpreterMemory.md in the
/// project): a block holds one value tree, and an address names a node
/// of it by a path of projections. Shapes are created on first write, so a
/// generic stack allocation needs no layout.
final class MemoryBlock {
  var value: InterpValue
  /// What the block is, for diagnostics.
  let kind: String
  /// The block's number in allocation order, for traces (`#<id>`).
  let id: Int
  var isLive = true
  /// Releases the block's value when the block goes.
  private let releaser: BlockReleaser

  init(_ value: InterpValue = .uninitialized, kind: String, id: Int, releaser: BlockReleaser) {
    self.value = value
    self.kind = kind
    self.id = id
    self.releaser = releaser
  }

  deinit {
    releaseValue()
  }

  /// Ends the block's life. Its value goes now rather than with the block,
  /// so that a block that holds a pointer to itself, or blocks that point
  /// to each other (`address_to_pointer`), do not keep each other alive
  /// once deallocated. Every access checks `isLive` before the value.
  func deallocate() {
    isLive = false
    releaseValue()
  }

  private func releaseValue() {
    switch value {
    case .int, .float, .function, .witness, .metatype, .bytes, .opaque, .uninitialized:
      return  // It holds no block.
    default:
      releaser.release(&value)
    }
  }
}

/// Releases the values of the blocks that go, one block at a time. A block
/// can hold a pointer to another (`address_to_pointer`), so a program can
/// chain as many blocks as it likes, and Swift would release such a chain
/// recursively, one host-stack frame per block, overflowing the compiler's
/// stack. Instead a block that goes moves its value here, and a block that
/// goes while values here are released only adds its own.
final class BlockReleaser {
  private var pending: [InterpValue] = []
  private var releasing = false

  /// Takes `value`, leaving `.uninitialized`, so that the block it was in
  /// releases nothing when it goes, and releases it.
  func release(_ value: inout InterpValue) {
    pending.append(exchange(&value, with: .uninitialized))
    if releasing { return }
    releasing = true
    // Dropping a value can free blocks, which add their values.
    while let value = pending.popLast() {
      _ = consume value
    }
    releasing = false
  }
}

/// One step from a value to a part of it.
enum PathComponent: Equatable, CustomStringConvertible {
  /// Field `index` of a struct or tuple with `count` fields.
  case field(Int, count: Int)
  /// The payload of enum case `index`.
  case payload(case: Int)

  /// Whether the component starts where its container starts: the first
  /// field of a struct or tuple, or an enum payload.
  var startsAtContainer: Bool {
    switch self {
    case .field(0, _), .payload: return true
    default: return false
    }
  }

  var description: String {
    switch self {
    case .field(let i, _): return ".\(i)"
    case .payload(let c): return ".payload(\(c))"
    }
  }
}

/// The address of a value in interpreter memory. Two addresses are equal if
/// they name the same node of the same block.
struct Address: CustomStringConvertible, Equatable {
  let block: MemoryBlock
  let path: [PathComponent]

  init(_ block: MemoryBlock, path: [PathComponent] = []) {
    self.block = block
    self.path = path
  }

  func appending(_ component: PathComponent) -> Address {
    var path = self.path
    path.append(component)
    return Address(block, path: path)
  }

  var description: String { "<\(block.kind)>" + path.map { $0.description }.joined() }

  static func == (lhs: Address, rhs: Address) -> Bool {
    lhs.block === rhs.block && lhs.path == rhs.path
  }

  /// The address with trailing projections at offset 0 removed: the first
  /// field of a struct or tuple, and an enum payload, start where their
  /// container starts. Two addresses with the same start are the same
  /// pointer in compiled code, which is what the runtime's exclusivity check
  /// compares. (A field after empty fields can also start at 0; that is not
  /// modeled.)
  var start: Address {
    var path = self.path
    while path.last?.startsAtContainer == true {
      path.removeLast()
    }
    return Address(block, path: path)
  }
}

/// A `Builtin.RawPointer`: an address plus a byte offset into the value
/// there. Only byte leaves, such as string literals, can be read through a
/// nonzero offset. `type`, for a pointer that `address_to_pointer` made, is
/// the type of the value at the address, in the frame that made it, which
/// `pointer_to_address` must ask for; a string literal's pointer has none.
struct Pointer: CustomStringConvertible {
  let address: Address
  let byteOffset: Int
  let type: CanonicalType?

  var description: String { "\(address)+\(byteOffset)" }
}

/// A coroutine started by `begin_apply`, the value of its token: the callee
/// frame while it is suspended at its `yield`. When `end_apply` resumes the
/// coroutine or `abort_apply` unwinds it, the frame moves to the frame stack
/// and the token keeps nothing. (A finished coroutine's token that kept its
/// frame would chain the frames of nested coroutines together, each holding
/// the token of the next, and Swift frees such a chain by recursing on the
/// compiler's stack once per link.)
final class Coroutine {
  /// The suspended frame; nil once the coroutine has been resumed or unwound.
  var frame: Frame?
  let resumeBlock: Int
  let unwindBlock: Int

  init(frame: Frame, resumeBlock: Int, unwindBlock: Int) {
    self.frame = frame
    self.resumeBlock = resumeBlock
    self.unwindBlock = unwindBlock
  }
}

/// A closure made by `partial_apply`: a callee and the arguments it captured,
/// which a call appends to its own arguments.
struct InterpClosure {
  /// A `.function` or `.witness` value.
  let callee: InterpValue
  let captured: [InterpValue]
  /// The callee's substitutions, already substituted with those of the frame
  /// that made the closure.
  let substitutions: SubstitutionMap
  /// The `partial_apply`, for computing a witness's substitutions.
  let site: Instruction
  /// 1 plus the depth of the deepest closure among the callee and the
  /// captured values. A closure's release recurses on the host stack
  /// through both, so both count toward the limit.
  let depth: Int
  /// For an on-stack closure called at most once, what releasing its
  /// context destroys that runs a deinit; nil if nothing does.
  let pendingRelease: PendingRelease?
}

/// The stop for releasing an on-stack closure's context, which destroys a
/// capture that runs a deinit, until a call of the closure takes the
/// consumed captures; a release after that stops too, since compiled code
/// destroys the taken captures again. Shared by the closure's copies, so
/// that a call through any of them counts.
final class PendingRelease {
  let stop: Trap
  var isTaken = false

  init(stop: Trap) {
    self.stop = stop
  }
}

/// A value held in an interpreter slot or in memory. Only the cases that
/// contain an `InterpValue` directly are boxed; scalars stay inline.
enum InterpValue: CustomStringConvertible {
  /// The depth of the deepest closure in the value: 0 if it holds none.
  /// Aggregates and enum payloads nest only as deep as their types do.
  var closureDepth: Int {
    switch self {
    case .closure(let c): return c.depth
    case .aggregate(let fields): return fields.reduce(0) { max($0, $1.closureDepth) }
    case .enumCase(_, let payload?): return payload.closureDepth
    default: return 0
    }
  }

  case int(IntValue)
  case float(FloatValue)
  /// A struct or tuple, fields in declaration order.
  case aggregate([InterpValue])
  /// An enum case with its payload, or nil for a case without one.
  indirect case enumCase(Int, InterpValue?)
  case function(Function)
  indirect case closure(InterpClosure)
  /// A `witness_method` result: the witness and the concrete conformance it
  /// was found in, for computing the witness's substitutions at the call.
  case witness(Function, Conformance)
  case metatype(CanonicalType)
  case address(Address)
  /// A pointer. Boxed, as is `pointerWord`'s: the type a pointer keeps makes
  /// `Pointer` the largest payload, which would make every value 40 bytes
  /// instead of 24.
  indirect case rawPointer(Pointer)
  /// A `Builtin.Word` made from a pointer by `ptrtoint_Word`. It keeps its
  /// pointer, so `inttoptr_Word` restores it; using it as a number traps.
  indirect case pointerWord(Pointer)
  /// A leaf of raw bytes, such as a string literal's contents.
  case bytes([UInt8])
  case coroutine(Coroutine)
  /// A value the interpreter cannot look into, such as `main`'s `argv`.
  /// Any use other than passing it on traps.
  case opaque(String)
  case uninitialized

  var description: String {
    switch self {
    case .int(let i): return i.description
    case .float(let f): return f.description
    case .closure(let c):
      // A closure of a closure leaves out its callee's text, so that a chain
      // of them gives a short message.
      if case .closure = c.callee {
        return "closure of a closure capturing \(c.captured.count)"
      }
      return "closure of \(c.callee) capturing \(c.captured.count)"
    case .aggregate(let fields): return "(" + fields.map { $0.description }.joined(separator: ", ") + ")"
    case .enumCase(let c, let p): return "case \(c)" + (p.map { "(\($0))" } ?? "")
    case .function(let f): return "@\(f.name)"
    case .witness(let f, _): return "witness @\(f.name)"
    // The type is the metatype's own, such as `@thick Int.Type`.
    case .metatype(let t): return t.printedName
    case .address(let a): return "address \(a)"
    case .rawPointer(let p): return "pointer \(p)"
    case .pointerWord(let p): return "word from pointer \(p)"
    case .bytes(let b): return "\(b.count) bytes"
    case .coroutine: return "<coroutine token>"
    case .opaque(let what): return "<\(what)>"
    case .uninitialized: return "<uninitialized>"
    }
  }

  /// The integer inside this value: the value itself, or the single field of a
  /// struct wrapper such as `Int32`.
  var unwrappedInt: IntValue? {
    switch self {
    case .int(let i): return i
    case .aggregate(let fields) where fields.count == 1: return fields[0].unwrappedInt
    default: return nil
    }
  }
}

/// A memory access the interpreter cannot give a meaning to.
struct MemoryError: StopReason {
  let message: String
  var kind: StopKind { .limitation }
  var category: StopCategory { .memory }
}

/// Reading and writing value trees along a path.
enum Memory {
  static func read(_ address: Address) throws -> InterpValue {
    try checkLive(address)
    let value = try get(address.block.value, address.path[...], address)
    if case .uninitialized = value {
      throw MemoryError(message: "read of uninitialized memory at \(address)")
    }
    return value
  }

  static func write(_ address: Address, _ value: InterpValue) throws {
    try checkLive(address)
    // Take the value out of the block while changing it, so that the arrays
    // along the path are uniquely referenced and change in place.
    var root = address.block.value
    address.block.value = .uninitialized
    defer { address.block.value = root }
    try set(&root, address.path[...], value, address)
  }

  static func checkLive(_ address: Address) throws {
    guard address.block.isLive else {
      throw MemoryError(message: "access to deallocated \(address.block.kind)")
    }
  }

  /// The value at `address`, or nil where `read` would stop, without the
  /// stop's message: for a value that is only looked at.
  static func peek(_ address: Address) -> InterpValue? {
    guard address.block.isLive else { return nil }
    var value = address.block.value
    for component in address.path {
      switch (component, value) {
      case (.field(let i, _), .aggregate(let fields)) where i < fields.count:
        value = fields[i]
      case (.payload(let c), .enumCase(let actual, let payload?)) where actual == c:
        value = payload
      default:
        return nil
      }
    }
    if case .uninitialized = value { return nil }
    return value
  }

  private static func get(_ value: InterpValue, _ path: ArraySlice<PathComponent>,
                          _ address: Address) throws -> InterpValue {
    guard let component = path.first else { return value }
    switch (component, value) {
    case (.field(let i, _), .aggregate(let fields)) where i < fields.count:
      return try get(fields[i], path.dropFirst(), address)
    case (.payload(let c), .enumCase(let actual, let payload)):
      guard c == actual, let payload else {
        throw MemoryError(message: "payload of case \(c) read from \(value) at \(address)")
      }
      return try get(payload, path.dropFirst(), address)
    case (_, .uninitialized):
      return .uninitialized
    default:
      throw MemoryError(message: "projection \(component) of \(value) at \(address)")
    }
  }

  /// Writes `new` at `path` inside `value`. A projection error stops the
  /// run; `value` then still holds what it held, though an uninitialized
  /// aggregate may have been given its fields.
  private static func set(_ value: inout InterpValue, _ path: ArraySlice<PathComponent>,
                          _ new: InterpValue, _ address: Address) throws {
    guard let component = path.first else {
      value = new
      return
    }
    switch component {
    case .field(let i, let count):
      var fields: [InterpValue]
      switch value {
      case .aggregate(let existing) where existing.count == count: fields = existing
      case .uninitialized: fields = Array(repeating: .uninitialized, count: count)
      default: throw MemoryError(message: "projection \(component) of \(value) at \(address)")
      }
      value = .uninitialized
      defer { value = .aggregate(fields) }
      try set(&fields[i], path.dropFirst(), new, address)
    case .payload(let c):
      // Writing a payload (init_enum_data_addr) selects the case; a later
      // inject_enum_addr of the same case keeps it.
      guard case .enumCase(c, var payload?) = value else {
        var payload = InterpValue.uninitialized
        try set(&payload, path.dropFirst(), new, address)
        value = .enumCase(c, payload)
        return
      }
      // Take the payload out while changing it, as with the fields above.
      value = .uninitialized
      defer { value = .enumCase(c, payload) }
      try set(&payload, path.dropFirst(), new, address)
    }
  }
}
