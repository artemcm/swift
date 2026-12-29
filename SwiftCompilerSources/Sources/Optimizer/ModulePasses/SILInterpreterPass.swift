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
/// With `-interpret-sil-stop-json=<file>`, the pass also writes how the run
/// ended to the file, after its diagnostics, as one JSON object on a line
/// (`StopRecord`). A path it cannot write is diagnosed.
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
    write(.limitation(function: nil, message: "no '\(entryPoint)' function to interpret in the module"), context)
    return
  }
  guard main.isDefinition else {
    context.diagnosticEngine.diagnose(.sil_interpreter_unsupported,
                                      "@\(entryPoint) is declared in this module but defined elsewhere",
                                      at: nil)
    write(.limitation(function: entryPoint, message: "@\(entryPoint) is declared in this module but defined elsewhere"),
          context)
    return
  }
  let config = context.options.assertConfiguration
  let assertConfiguration = config == .unknown ? 0 : config.integerValue

  // `main`'s arguments (argc and argv for a program) are not modelled yet:
  // the program may pass them on, but any use of them traps.
  let arguments = main.arguments.indices.map { "argument \($0) of main" }
  let trace = TraceOptions(level: TraceLevel(rawValue: context.options.interpreterTraceLevel) ?? .none,
                           functions: context.options.interpreterTraceFunctions,
                           recentEvents: context.options.interpreterRecentEvents)
  var engine = Engine(host: PassHost(context: context), assertConfiguration: assertConfiguration, trace: trace,
                      stepLimit: context.options.interpreterMaxSteps)
  let outcome = engine.run(main, opaqueArguments: arguments)

  // The engine wrote the program's output through `PassHost` as the program
  // ran, so all of it comes before any diagnostic.
  let status: Int?
  let trapped: Bool
  let record: StopRecord
  switch outcome {
  case .returned(let integer, let description):
    status = integer
    trapped = false
    if integer == nil && context.options.interpretSIL {
      // An exit status the interpreter cannot know, such as main's opaque
      // argc returned as is.
      context.diagnosticEngine.diagnose(.sil_interpreter_unsupported,
                                        "main returned \(description), which is not an integer", at: nil)
      record = .limitation(function: entryPoint, message: "main returned \(description), which is not an integer",
                           steps: engine.stepCount)
    } else {
      let shown = integer.map { String($0) } ?? description
      // The status a POSIX parent sees: the return value's low 8 bits. Only
      // sil-opt runs a main that returns something else to its end, and its
      // record has no status.
      record = StopRecord(kind: "exit", category: "returned", function: entryPoint,
                          message: "main returned \(shown)", status: integer.map { $0 & 0xFF },
                          steps: engine.stepCount)
      if !context.options.interpretSIL {
        let separator = engine.outputEndsLine ? "" : "\n"
        _ = writeToStdout(Array((separator + "sil-interpreter: main returned \(shown)\n").utf8), context)
      }
    }
  case .stopped(let stop):
    // A trap of the program ends it with the status of a native trap; a
    // limitation of the interpreter, or a result it leaves undefined, means
    // the program did not run to its end, so there is no status and the
    // frontend fails.
    switch stop.kind {
    case .limitation, .undefined: status = nil
    case .trap: status = context.bridgedPassContext.getNativeTrapExitStatus()
    case .abort: status = 128 + 6  // SIGABRT
    }
    trapped = stop.kind.isProgramFailure
    diagnose(stop, context)
    // The default diagnostic style holds diagnostics back, to group them by
    // file. They are flushed here, whatever the trace, so that they come
    // before the report of recent events, and the record's location is taken
    // after they print (a macro expansion's file is the copy that printing
    // writes, if it writes one).
    context.diagnosticEngine.flush()
    // A stop with no frame is one in pushing the entry point's own frame
    // (its body cannot be decoded, say), so it is the entry point's.
    let frame = stop.backtrace.first
    record = StopRecord(kind: stop.kind.rawValue, category: stop.category.rawValue, instruction: frame?.instruction,
                        function: frame?.function.name.string ?? entryPoint, message: stop.message,
                        status: status, steps: engine.stepCount)
    // How the run got there, unless a trace of calls already shows it.
    let recent = engine.recentEvents()
    if trace.level < .calls && !recent.isEmpty {
      debugLog(prefix: false, "recent interpreter events, oldest first:")
      for line in recent {
        debugLog(prefix: false, line)
      }
    }
  }
  write(record, context)
  if context.options.interpretSIL, let status {
    context.bridgedPassContext.setInterpretedProgramExitStatus(status, trapped)
  }
}

/// How the run ended, as -interpret-sil-stop-json writes it: the kind (a
/// `StopKind`, or `exit`) and category (a `StopCategory`, or `returned` for
/// an exit); the instruction it stopped at; the function, as a SIL name; the
/// message, as the stop's diagnostic has it; the exit status, as a POSIX
/// parent sees it; and the steps the run took (terminators plus calls).
private struct StopRecord {
  let kind: String
  let category: String
  var instruction: Instruction? = nil
  let function: String?
  let message: String
  var status: Int? = nil
  var steps = 0

  /// The record of a limitation the pass itself stops at, rather than the
  /// engine. (Each message repeats its diagnostic's, which the stop-coverage
  /// check reads only as a literal at the `diagnose` call;
  /// `Inputs/stop_record.py` checks that the two agree.)
  static func limitation(function: String?, message: String, steps: Int = 0) -> StopRecord {
    StopRecord(kind: StopKind.limitation.rawValue, category: StopCategory.run.rawValue, function: function,
               message: message, steps: steps)
  }

  /// One JSON object on a line, with the fields in this order: `kind`,
  /// `category`, `instruction` (its SIL name, such as `alloc_ref`),
  /// `builtin` (the builtin's name, if the instruction is one), `function`,
  /// `location` (`file`, `line` and `column`, as the stop's LLVM-style
  /// diagnostic shows them: the default style shows a macro expansion's file
  /// as `macro expansion #<name>`), `message`, `status` and `steps`. A field
  /// that does not apply is null.
  func json(_ diags: DiagnosticEngine) -> String {
    let location = instruction.flatMap { position(of: $0, diags) }.map { loc in
      let (file, line, column) = diags.position(of: loc)
      return "{\"file\": \(jsonString(file)), \"line\": \(line), \"column\": \(column)}"
    }
    let fields: [(String, String?)] = [
      ("kind", jsonString(kind)),
      ("category", jsonString(category)),
      ("instruction", instruction.map { jsonString($0.kindName.string) }),
      ("builtin", (instruction as? BuiltinInst).map { jsonString($0.name.string) }),
      ("function", function.map(jsonString)),
      ("location", location),
      ("message", jsonString(message)),
      ("status", status.map { String($0) }),
      ("steps", String(steps)),
    ]
    return "{" + fields.map { "\"\($0.0)\": \($0.1 ?? "null")" }.joined(separator: ", ") + "}\n"
  }
}

/// `text` as a JSON string, quoted and escaped as llvm::json writes it.
private func jsonString(_ text: String) -> String {
  text._withBridgedStringRef { String(taking: BridgedPassContext.jsonQuoted($0)) }
}

/// Writes `record` to the -interpret-sil-stop-json file, which it creates:
/// the frontend and sil-opt took an earlier record away before the run, and
/// anything at the path now stays (`prepareInterpreterStopRecord`). Or
/// diagnoses why it cannot; does nothing without the option.
private func write(_ record: StopRecord, _ context: ModulePassContext) {
  let path = context.options.interpreterStopJSONPath
  if path.isEmpty {
    return
  }
  let text = record.json(context.diagnosticEngine)
  let error = path._withBridgedStringRef { bridgedPath in
    text._withBridgedStringRef { bridgedText in
      String(taking: context.bridgedPassContext.writeNewFile(bridgedPath, bridgedText))
    }
  }
  if !error.isEmpty {
    context.diagnosticEngine.diagnose(.error_opening_output, path, error, at: nil)
  }
}

/// Writes `bytes` to stdout; returns why they could not be written, or nil.
private func writeToStdout(_ bytes: [UInt8], _ context: ModulePassContext) -> String? {
  if bytes.isEmpty { return nil }
  let error = bytes.withUnsafeBufferPointer {
    String(taking: context.bridgedPassContext.writeToStdout(BridgedStringRef(data: $0.baseAddress, count: $0.count)))
  }
  return error.isEmpty ? nil : error
}

/// The frames shown before and after an elided middle of a deep stack.
private let innerFramesShown = 8
private let outerFramesShown = 2

private func diagnose(_ stop: Stop, _ context: ModulePassContext) {
  let diags = context.diagnosticEngine
  let frames = stop.backtrace
  diags.diagnose(stop.kind.isProgramFailure ? .sil_interpreter_trap : .sil_interpreter_unsupported, stop.message,
                 at: frames.first.flatMap { position(of: $0.instruction, diags) })
  let elided = frames.count - innerFramesShown - outerFramesShown
  for (depth, frame) in frames.enumerated() {
    if elided > 1 && depth >= innerFramesShown && depth < frames.count - outerFramesShown {
      if depth == innerFramesShown {
        diags.diagnose(.sil_interpreter_elided_frames, elided, at: nil)
      }
      continue
    }
    diags.diagnose(.sil_interpreter_frame, frame.functionName,
                   at: position(of: frame.instruction, diags))
  }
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

  func deinitFunction(of nominal: NominalTypeDecl) -> Function? {
    context.lookupDeinit(ofNominal: nominal)
  }

  func isAvailable(_ query: OSVersionQuery, versions: [Int]) -> OSVersionAnswer {
    let answer = versions.withBridgedArrayRef {
      context.bridgedPassContext.isOSVersionQueryTrue(query.rawValue, $0)
    }
    switch answer {
    case -3: return .unversioned
    case -2: return .truncated
    case ..<0: return .notApplicable
    default: return .atLeast(answer != 0)
    }
  }

  func checksAtRunTime(_ access: BeginAccessInst) -> Bool {
    context.bridgedPassContext.checksAccessAtRunTime(access.bridged)
  }

  var onceTrapsOnReentry: Bool {
    context.bridgedPassContext.targetOSIsDarwin()
  }

  func write(output bytes: [UInt8]) -> String? {
    writeToStdout(bytes, context)
  }
}
