//===--- EngineTracing.swift - The engine's trace hooks -------------------===//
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
  /// The trace level in `frame`: the chosen level inside the traced
  /// functions, at most `.calls` elsewhere.
  func level(in frame: Frame) -> TraceLevel {
    frame.traced ? tracer.level : min(tracer.level, .calls)
  }

  func emit(_ text: String, depth: Int) {
    tracer.emit(step: steps, depth: depth, text)
  }

  static func formatted(_ slots: [Slot], in frame: Frame) -> String {
    slots.map { Tracer.format(frame.slots[$0]) }.joined(separator: ", ")
  }

  /// A call, at the caller's depth.
  mutating func traceCall(_ function: Function, _ arguments: [InterpValue],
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
  mutating func traceEvent(_ kind: RecentEvent.Kind, of frame: Frame, _ text: @autoclosure () -> String,
                                   depth: Int? = nil) {
    let at = depth ?? max(0, frames.count - 2)
    tracer.record(RecentEvent(step: steps, depth: at, kind: kind, function: frame.code.function))
    if tracer.level >= .calls {
      emit(text(), depth: at)
    }
  }

  /// The block `frame` now runs, with its arguments.
  mutating func traceBlockEntry(_ frame: Frame) {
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
  mutating func traceInstruction(in frame: Frame) {
    let inst = frame.currentInstruction
    let results = frame.code.results[frame.block][frame.index]
    let values = results.isEmpty ? "" : "  // " + Engine.formatted(results, in: frame)
    emit(frame.code.text(of: inst) + values, depth: frames.count - 1)
    flushMemoryEvents()
  }

  mutating func traceMemory(_ text: @autoclosure () -> String, in frame: Frame) {
    if level(in: frame) >= .memory {
      tracer.pendingMemory.append(text())
    }
  }

  mutating func flushMemoryEvents() {
    if tracer.pendingMemory.isEmpty { return }
    for line in tracer.pendingMemory {
      emit(line, depth: frames.count - 1)
    }
    tracer.pendingMemory.removeAll()
  }
}
