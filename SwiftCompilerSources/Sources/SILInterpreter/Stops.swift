//===--- Stops.swift - How a run stops, and what it reports ---------------===//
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

extension Engine {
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
}
