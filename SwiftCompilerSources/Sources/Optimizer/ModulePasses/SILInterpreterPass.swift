//===--- SILInterpreterPass.swift - Interpret a module's main function ----===//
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
import Basic
import SIL
import SILInterpreter
import OptimizerBridging

/// Runs the module's `main` function by interpreting its SIL. What the program
/// writes goes to stdout. A trap of the program is diagnosed as an error at
/// the trapping instruction, with a note for each frame of the interpreted
/// stack; so is a construct the interpreter cannot run yet, with a different
/// message ("cannot interpret program").
///
/// Under `-interpret-sil` the pass hands the program's exit status to the
/// frontend: the value `main` returned, or, if it trapped, the status a shell
/// reports for a program killed by a trap on the target (133 for SIGTRAP; 132
/// for SIGILL on x86, where a trap is `ud2`), or 134 (SIGABRT) for a failure
/// the runtime reports with `abort()`. Run directly, for example with
/// `sil-opt -sil-interpreter`, it prints the status instead:
///
///   sil-interpreter: main returned <value>
///
/// The interpreter expects canonical OSSA: the module after the mandatory
/// pipeline, before ownership lowering. It does not modify the module, apart
/// from deserializing bodies it calls.
///
/// The pass is only a driver: the interpreter is the `SILInterpreter` module,
/// and this pass gives it the compiler services it needs (`PassHost`).
let silInterpreter = ModulePass(name: "sil-interpreter") {
  (context: ModulePassContext) in

  // The entry point's SIL name: `main`, `__main_argc_argv` on WebAssembly,
  // or the -entry-point-function-name.
  let entryPoint = String(taking: context.bridgedPassContext.getEntryPointFunctionName())
  guard let main = context.lookupFunction(name: entryPoint) else {
    context.diagnosticEngine.diagnose(.sil_interpreter_no_main, entryPoint, at: nil)
    return
  }
  guard main.isDefinition else {
    context.diagnosticEngine.diagnose(.sil_interpreter_unsupported,
                                      "@\(entryPoint) is declared in this module but defined elsewhere",
                                      at: nil)
    return
  }
  let assertConfiguration: Int
  switch context.options.assertConfiguration {
  case .debug, .unknown: assertConfiguration = 0
  case .release: assertConfiguration = 1
  case .unchecked: assertConfiguration = 2
  }

  // `main`'s arguments (argc and argv for a program) are not modelled yet:
  // the program may pass them on, but any use of them traps.
  let arguments = main.arguments.indices.map { "argument \($0) of main" }
  let trace = TraceOptions(level: TraceLevel(rawValue: context.options.interpreterTraceLevel) ?? .none,
                           functions: context.options.interpreterTraceFunctions,
                           recentEvents: context.options.interpreterRecentEvents)
  var engine = Engine(host: PassHost(context: context), assertConfiguration: assertConfiguration,
                      checksExclusivity: context.options.enforceExclusivityDynamic, trace: trace)
  let outcome = engine.run(main, opaqueArguments: arguments)

  // The program's output first, byte for byte, and flushed, so that it comes
  // before any diagnostic.
  writeToStdout(engine.output, context)

  let status: Int?
  switch outcome {
  case .returned(let integer, let description):
    if let integer {
      status = integer
    } else if context.options.interpretSIL {
      // An exit status the interpreter cannot know, such as main's opaque
      // argc returned as is.
      status = nil
      context.diagnosticEngine.diagnose(.sil_interpreter_unsupported,
                                        "main returned \(description), which is not an integer", at: nil)
    } else {
      status = 0
    }
    if !context.options.interpretSIL {
      let shown = integer.map { String($0) } ?? description
      let separator = engine.output.isEmpty || engine.output.last == UInt8(ascii: "\n") ? "" : "\n"
      writeToStdout(Array((separator + "sil-interpreter: main returned \(shown)\n").utf8), context)
    }
  case .stopped(let stop):
    // A trap of the program ends it with the status of a native trap; a
    // limitation of the interpreter means the program did not run to its
    // end, so there is no status and the frontend fails.
    let abortStatus = 128 + 6  // SIGABRT
    status = !stop.isProgramTrap ? nil
           : stop.isAbort ? abortStatus : context.bridgedPassContext.getNativeTrapExitStatus()
    diagnose(stop, context)
    // How the run got there, unless a trace of calls already shows it.
    let recent = engine.recentEvents()
    if trace.level < .calls && !recent.isEmpty {
      debugLog(prefix: false, "recent interpreter events, oldest first:")
      for line in recent {
        debugLog(prefix: false, line)
      }
    }
  }
  if context.options.interpretSIL, let status {
    context.bridgedPassContext.setInterpretedProgramExitStatus(status, trapped(outcome))
  }
}

private func trapped(_ outcome: Outcome) -> Bool {
  if case .stopped(let stop) = outcome {
    return stop.isProgramTrap
  }
  return false
}

private func writeToStdout(_ bytes: [UInt8], _ context: ModulePassContext) {
  if bytes.isEmpty { return }
  bytes.withUnsafeBufferPointer {
    context.bridgedPassContext.writeToStdout(BridgedStringRef(data: $0.baseAddress, count: $0.count))
  }
}

/// The frames shown before and after an elided middle of a deep stack.
private let innerFramesShown = 8
private let outerFramesShown = 2

private func diagnose(_ stop: Stop, _ context: ModulePassContext) {
  let diags = context.diagnosticEngine
  let frames = stop.backtrace
  diags.diagnose(stop.isProgramTrap ? .sil_interpreter_trap : .sil_interpreter_unsupported, stop.message,
                 at: frames.first.flatMap { position(of: $0.instruction, diags) })
  for (depth, frame) in frames.enumerated() {
    let elided = frames.count - innerFramesShown - outerFramesShown
    if elided > 1 && depth >= innerFramesShown && depth < frames.count - outerFramesShown {
      if depth == innerFramesShown {
        diags.diagnose(.sil_interpreter_elided_frames, elided, at: nil)
      }
      continue
    }
    diags.diagnose(.sil_interpreter_frame, name(of: frame.function),
                   at: position(of: frame.instruction, diags))
  }
}

/// The declaration's base name if the function has one, such as `'double'`,
/// otherwise its SIL name. The note's position tells overloads apart.
private func name(of function: Function) -> String {
  if let decl = function.location.decl as? ValueDecl {
    return "'\(decl.userFacingName)'"
  }
  return "@\(function.name)"
}

private func position(of inst: Instruction, _ diags: DiagnosticEngine) -> SourceLoc? {
  inst.location.getSourceLocation(diagnosticEngine: diags)
}

/// The compiler services of `InterpreterHost`, from the pass's context.
private struct PassHost: InterpreterHost {
  let context: ModulePassContext

  func loadBody(of function: Function) -> Bool {
    context.loadFunction(function: function, loadCalleesRecursively: false)
  }

  func loadWitnessTable(for conformance: Conformance) -> WitnessTable? {
    context.loadWitnessTable(for: conformance)
  }

  func witnessSubstitutions(applySite: Instruction, witness: Function, conformance: Conformance,
                            original: SubstitutionMap) -> SubstitutionMap {
    context.getWitnessMethodSubstitutions(applySite: applySite, witness: witness, conformance: conformance,
                                          originalSubstitutions: original)
  }

  func layout(_ query: LayoutQuery, of type: Type) -> Int? {
    switch query {
    case .size: return type.getStaticSize(context: context)
    case .stride: return type.getStaticStride(context: context)
    case .alignment: return type.getStaticAlignment(context: context)
    }
  }

  func enumTag(ofCase caseIndex: Int, in type: Type) -> Int? {
    let tag = context.bridgedPassContext.getEnumTagIndex(type.bridged, caseIndex)
    return tag < 0 ? nil : tag
  }

  func isAvailable(_ query: OSVersionQuery, versions: [Int]) -> Bool? {
    let answer = versions.withBridgedArrayRef {
      context.bridgedPassContext.isOSVersionQueryTrue(query.rawValue, $0)
    }
    return answer < 0 ? nil : answer != 0
  }
}
