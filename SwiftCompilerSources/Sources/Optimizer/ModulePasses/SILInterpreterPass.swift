//===--- SILInterpreterPass.swift - Interpret a module's main function ---===//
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
/// frontend: the value `main` returned, or 133 if it trapped, as a shell
/// reports a program killed by SIGTRAP. Run directly, for example with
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

  guard let main = context.lookupFunction(name: "main") else {
    context.diagnosticEngine.diagnose(.sil_interpreter_no_main, at: nil)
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
                      trace: trace)
  let outcome = engine.run(main, opaqueArguments: arguments)

  // The program's output first, so that it comes before any diagnostic.
  let output = String(decoding: engine.output, as: UTF8.self)
  print(output, terminator: "")

  let status: Int?
  switch outcome {
  case .returned(let integer, let description):
    status = integer ?? 0
    if !context.options.interpretSIL {
      let shown = integer.map { String($0) } ?? description
      print((output.isEmpty || output.hasSuffix("\n") ? "" : "\n")
            + "sil-interpreter: main returned \(shown)")
    }
  case .stopped(let stop):
    // A trap of the program ends it with the status of a native trap; a
    // limitation of the interpreter means the program did not run to its
    // end, so there is no status and the frontend fails.
    status = stop.isProgramTrap ? 133 : nil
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
    context.bridgedPassContext.setInterpretedProgramExitStatus(status)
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
    let bridged = context.bridgedPassContext
    let value: Int
    switch query {
    case .size: value = bridged.getStaticSize(type.bridged)
    case .stride: value = bridged.getStaticStride(type.bridged)
    case .alignment: value = bridged.getStaticAlignment(type.bridged)
    }
    return value >= 0 ? value : nil
  }

  var deploymentTarget: (Int, Int, Int) {
    let bridged = context.bridgedPassContext
    return (bridged.getMinPlatformVersionComponent(0), bridged.getMinPlatformVersionComponent(1),
            bridged.getMinPlatformVersionComponent(2))
  }
}
