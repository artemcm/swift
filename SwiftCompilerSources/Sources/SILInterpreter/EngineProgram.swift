//===--- EngineProgram.swift - What a program sees of its host ------------===//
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
  mutating func flushOutput() throws {
    if pendingOutput.isEmpty { return }
    let failure = host.write(output: pendingOutput)
    pendingOutput.removeAll(keepingCapacity: true)
    if let failure {
      throw limitation("the program's output cannot be written: \(failure)")
    }
  }
}

struct OSVersionKey: Hashable {
  let query: OSVersionQuery
  let versions: [Int]
}
