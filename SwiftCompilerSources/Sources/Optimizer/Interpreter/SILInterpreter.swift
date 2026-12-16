//===--- SILInterpreter.swift - Interpret a module's main function -------===//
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
  let arguments = main.arguments.enumerated().map {
    InterpValue.opaque("argument \($0.offset) of main")
  }
  var engine = Engine(context: context, assertConfiguration: assertConfiguration)
  let outcome = engine.run(main, arguments: arguments)

  // The program's output first, so that it comes before any diagnostic.
  let output = String(decoding: engine.output, as: UTF8.self)
  print(output, terminator: "")

  let status: Int?
  switch outcome {
  case .returned(let value):
    status = value.unwrappedInt.map { Int($0.signed) } ?? 0
    if !context.options.interpretSIL {
      let shown = value.unwrappedInt.map { String($0.signed) } ?? value.description
      print((output.isEmpty || output.hasSuffix("\n") ? "" : "\n")
            + "sil-interpreter: main returned \(shown)")
    }
  case .trapped(let trap):
    // A trap of the program ends it with the status of a native trap; a
    // limitation of the interpreter means the program did not run to its
    // end, so there is no status and the frontend fails.
    status = trap.isProgramTrap ? 133 : nil
    diagnose(trap, context)
  }
  if context.options.interpretSIL, let status {
    context.bridgedPassContext.setInterpretedProgramExitStatus(status)
  }
}

/// The frames shown before and after an elided middle of a deep stack.
private let innerFramesShown = 8
private let outerFramesShown = 2

private func diagnose(_ trap: Trap, _ context: ModulePassContext) {
  let diags = context.diagnosticEngine
  let frames = trap.backtrace
  diags.diagnose(trap.isProgramTrap ? .sil_interpreter_trap : .sil_interpreter_unsupported, trap.message,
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
