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

import SIL

/// Runs the module's `main` function by interpreting its SIL, then prints what
/// the program wrote and how it ended:
///
///   <program output>
///   sil-interpreter: main returned <value>
///
/// or, when execution stops early,
///
///   sil-interpreter: trap: <reason>
///     #0 @<innermost function> at <position or instruction>
///     ...
///
/// The interpreter expects canonical OSSA: the module after the mandatory
/// pipeline, before ownership lowering. It does not modify the module.
let silInterpreter = ModulePass(name: "sil-interpreter") {
  (context: ModulePassContext) in

  guard let main = context.lookupFunction(name: "main") else {
    print("sil-interpreter: no function @main in the module")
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
  var engine = Engine(assertConfiguration: assertConfiguration)
  let outcome = engine.run(main, arguments: arguments)

  var text = String(decoding: engine.output, as: UTF8.self)
  if !text.isEmpty && !text.hasSuffix("\n") {
    text += "\n"
  }
  switch outcome {
  case .returned(let value):
    let shown = value.unwrappedInt.map { String($0.signed) } ?? value.description
    text += "sil-interpreter: main returned \(shown)\n"
  case .trapped(let trap):
    text += "sil-interpreter: trap: \(trap.message)\n"
    for frame in trap.backtrace {
      text += "  \(frame)\n"
    }
  }
  print(text, terminator: "")
}
