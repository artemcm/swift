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

import SIL

/// One activation of an interpreted function. Frames live on the engine's
/// own stack, so interpreted recursion never grows the host stack.
final class Frame {
  let code: DecodedFunction
  var slots: [InterpValue]
  var block = 0
  var index = 0
  /// The caller's slot that receives this frame's return value.
  let resultSlot: Slot

  init(code: DecodedFunction, arguments: [InterpValue], resultSlot: Slot) {
    self.code = code
    self.slots = Array(repeating: .uninitialized, count: code.slotCount)
    self.resultSlot = resultSlot
    for (slot, value) in zip(code.blockArguments[0], arguments) {
      slots[slot] = value
    }
  }

  var currentInstruction: Instruction { code.instructions[block][index] }
}

/// Why execution stopped before `main` returned.
struct Trap: Error {
  let message: String
  /// Innermost frame first, numbered by depth: function name and the
  /// position of the current instruction. Deep stacks elide middle frames.
  let backtrace: [String]
}

/// The result of interpreting a program.
enum Outcome {
  case returned(InterpValue)
  case trapped(Trap)
}

/// Limits that stop a run which would not end, with a backtrace.
struct Limits {
  /// Terminators plus calls, as rustc counts terminators.
  var steps = 100_000_000
  var frames = 10_000
}

/// Interprets SIL functions. The policy for functions without a body is the
/// shim table (`Shims.swift`); a missing body with no shim traps.
struct Engine {
  private var decoded: [Function: DecodedFunction] = [:]
  private var frames: [Frame] = []
  private var steps = 0
  private let limits: Limits
  private let assertConfiguration: Int
  /// Bytes the program wrote through `putchar`.
  private(set) var output: [UInt8] = []

  init(limits: Limits = Limits(), assertConfiguration: Int) {
    self.limits = limits
    self.assertConfiguration = assertConfiguration
  }

  mutating func run(_ function: Function, arguments: [InterpValue]) -> Outcome {
    do {
      try push(function, arguments: arguments, resultSlot: -1)
      return .returned(try loop())
    } catch let trap as Trap {
      return .trapped(trap)
    } catch {
      return .trapped(Trap(message: "\(error)", backtrace: backtrace()))
    }
  }

  // MARK: - The loop

  private mutating func loop() throws -> InterpValue {
    while let frame = frames.last {
      let op = frame.code.code[frame.block][frame.index]
      switch op {
      case .integerLiteral(let dst, let value):
        frame.slots[dst] = .int(value)
        frame.index += 1
      case .functionRef(let dst, let function):
        frame.slots[dst] = .function(function)
        frame.index += 1
      case .aggregate(let dst, let fields):
        frame.slots[dst] = .aggregate(fields.map { frame.slots[$0] })
        frame.index += 1
      case .extract(let dst, let source, let field):
        guard case .aggregate(let fields) = frame.slots[source], field < fields.count else {
          throw trap("extract of field \(field) from \(frame.slots[source])")
        }
        frame.slots[dst] = fields[field]
        frame.index += 1
      case .builtin(let dst, let builtin, let arguments):
        let values = try arguments.map { try integer(frame.slots[$0]) }
        do {
          frame.slots[dst] = try Builtins.evaluate(builtin, values)
        } catch let error as BuiltinError {
          throw trap(error.message)
        }
        frame.index += 1
      case .condFail(let condition, let message):
        if try integer(frame.slots[condition]).isTrue {
          throw trap(message.isEmpty ? "cond_fail" : message)
        }
        frame.index += 1
      case .apply(let dst, let callee, let arguments):
        try countStep()
        guard case .function(let function) = frame.slots[callee] else {
          throw trap("apply of a callee that is not a function: \(frame.slots[callee])")
        }
        let values = arguments.map { frame.slots[$0] }
        if function.isDefinition {
          try push(function, arguments: values, resultSlot: dst)
          // The caller resumes after the apply when the callee returns.
        } else if let shim = Shims.lookup(function) {
          frame.slots[dst] = try shim(&self, values)
          frame.index += 1
        } else {
          throw trap("no SIL body for @\(function.name), and no shim")
        }
      case .branch(let edge):
        try countStep()
        enter(edge, in: frame)
      case .condBranch(let condition, let onTrue, let onFalse):
        try countStep()
        enter(try integer(frame.slots[condition]).isTrue ? onTrue : onFalse, in: frame)
      case .return(let slot):
        try countStep()
        let value = frame.slots[slot]
        frames.removeLast()
        guard let caller = frames.last else { return value }
        caller.slots[frame.resultSlot] = value
        caller.index += 1
      case .unreachable:
        throw trap("unreachable executed")
      case .nop:
        frame.index += 1
      case .unsupported(let what):
        throw trap(what)
      }
    }
    fatalError("the interpreter's frame stack emptied without a return")
  }

  /// Takes a branch. Block arguments are a parallel copy: every source slot is
  /// read before any target slot is written.
  private func enter(_ edge: Edge, in frame: Frame) {
    let values = edge.arguments.map { frame.slots[$0] }
    for (slot, value) in zip(frame.code.blockArguments[edge.block], values) {
      frame.slots[slot] = value
    }
    frame.block = edge.block
    frame.index = 0
  }

  private mutating func push(_ function: Function, arguments: [InterpValue], resultSlot: Slot) throws {
    if frames.count >= limits.frames {
      throw trap("frame limit of \(limits.frames) reached")
    }
    let code: DecodedFunction
    if let existing = decoded[function] {
      code = existing
    } else {
      do {
        code = try Decoder.decode(function, assertConfiguration: assertConfiguration)
      } catch let error as DecodeError {
        throw trap(error.message)
      }
      decoded[function] = code
    }
    if code.blockArguments[0].count != arguments.count {
      throw trap("@\(function.name) takes \(code.blockArguments[0].count) arguments, called with \(arguments.count)")
    }
    frames.append(Frame(code: code, arguments: arguments, resultSlot: resultSlot))
  }

  private mutating func countStep() throws {
    steps += 1
    if steps > limits.steps {
      throw trap("step limit of \(limits.steps) reached")
    }
  }

  // MARK: - Helpers

  private func integer(_ value: InterpValue) throws -> IntValue {
    guard case .int(let i) = value else {
      throw trap("expected an integer, found \(value)")
    }
    return i
  }

  func trap(_ message: String) -> Trap {
    Trap(message: message, backtrace: backtrace())
  }

  private func backtrace() -> [String] {
    let lines = frames.reversed().enumerated().map { depth, frame in
      "#\(depth) @\(frame.code.function.name) at \(describe(frame.currentInstruction))"
    }
    // Keep deep stacks readable: the innermost frames, then the outermost.
    let (inner, outer) = (8, 2)
    if lines.count <= inner + outer + 1 { return lines }
    return Array(lines.prefix(inner)) + ["... \(lines.count - inner - outer) more frames"]
      + Array(lines.suffix(outer))
  }

  /// A source position when the location has one (deserialized bodies do),
  /// otherwise the instruction's text.
  private func describe(_ inst: Instruction) -> String {
    if let (path, line, column) = inst.location.fileNameAndPosition {
      return "\(path):\(line):\(column)"
    }
    return "`\(Engine.text(of: inst))`"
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

  mutating func write(byte: UInt8) {
    output.append(byte)
  }
}
