//===--- Options.swift ----------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2022 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import SIL
import OptimizerBridging

struct Options {
  let _bridged: BridgedPassContext

  var enableStackProtection: Bool {
    _bridged.enableStackProtection()
  }

  /// The frontend runs the program by interpreting its SIL (-interpret-sil).
  var interpretSIL: Bool {
    _bridged.interpretSIL()
  }

  /// Whether accesses marked `[dynamic]` are checked at run time
  /// (-enforce-exclusivity=checked, the default).
  var enforceExclusivityDynamic: Bool {
    _bridged.enforceExclusivityDynamic()
  }

  /// -interpret-sil-trace: 0 none, 1 calls, 2 blocks, 3 insts, 4 memory.
  var interpreterTraceLevel: Int {
    _bridged.getInterpreterTraceLevel()
  }

  /// -interpret-sil-trace-function, in order.
  var interpreterTraceFunctions: [String] {
    (0..<_bridged.getInterpreterTraceFunctionCount()).map {
      String(_bridged.getInterpreterTraceFunction($0))
    }
  }

  /// -interpret-sil-recent.
  var interpreterRecentEvents: Int {
    _bridged.getInterpreterRecentEvents()
  }

  /// -interpret-sil-stop-json; empty for none.
  var interpreterStopJSONPath: String {
    String(_bridged.getInterpreterStopJSONPath())
  }

  /// -interpret-sil-max-steps; nil for the interpreter's own default.
  var interpreterMaxSteps: Int? {
    let steps = _bridged.getInterpreterMaxSteps()
    return steps > 0 ? steps : nil
  }

  var useAggressiveReg2MemForCodeSize : Bool {
    _bridged.useAggressiveReg2MemForCodeSize()
  }

  var enableMoveInoutStackProtection: Bool {
    _bridged.enableMoveInoutStackProtection()
  }

  func enableSimplification(for inst: Instruction) -> Bool {
    _bridged.enableSimplificationFor(inst.bridged)
  }

  /// False if the mandatory verification is disabled for `function`, e.g. with `-sil-verify-none`.
  func enableMandatoryVerification(for function: Function) -> Bool {
    _bridged.enableMandatoryVerification(function.bridged)
  }

  var noAllocations: Bool {
    _bridged.noAllocations()
  }

  var enableEmbeddedSwift: Bool {
    hasFeature(.Embedded)
  }

  var enableMergeableTraps: Bool {
    _bridged.enableMergeableTraps()
  }

  func hasFeature(_ feature: BridgedFeature) -> Bool {
    _bridged.hasFeature(feature)
  }

  func shouldRemoveCondFail(withMessage message: StringRef, inFunction: StringRef) -> Bool {
    _bridged.shouldRemoveCondFail(message._bridged, inFunction._bridged)
  }

  // The values for the assert_configuration call are:
  // 0: Debug
  // 1: Release
  // 2: Fast / Unchecked
  enum AssertConfiguration {
    case debug
    case release
    case unchecked
    case unknown

    var integerValue: Int {
      switch self {
      case .debug:      return 0
      case .release:    return 1
      case .unchecked:  return 2
      case .unknown:    fatalError()
      }
    }
  }

  var assertConfiguration: AssertConfiguration {
    switch _bridged.getAssertConfiguration() {
      case .Debug:               return .debug
      case .Release:             return .release
      case .Unchecked:           return .unchecked
      default:                   return .unknown
    }
  }
}
