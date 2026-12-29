//===--- Tracer.swift - Traces of the SIL interpreter's work --------------===//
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

/// How much of its work the interpreter traces. Each level includes the
/// ones before it.
public enum TraceLevel: Int, Comparable {
  case none
  /// Calls and how each callee resolved; returns, throws, and coroutine
  /// events with their values; each byte the program writes.
  case calls
  /// Each block entered, with its arguments.
  case blocks
  /// Each instruction executed, as SIL text, with the values it produced.
  case insts
  /// Memory allocations, reads, writes, takes, and deallocations.
  case memory

  public static func < (lhs: TraceLevel, rhs: TraceLevel) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

public struct TraceOptions {
  public var level: TraceLevel
  /// Functions (SIL name or declaration name) inside which, with their
  /// callees, the trace has `level`; elsewhere it is at most `.calls`. Empty
  /// means everywhere.
  public var functions: [String]
  /// Events kept for `Engine.recentEvents()`, the report after a stop.
  public var recentEvents: Int

  public init(level: TraceLevel = .none, functions: [String] = [], recentEvents: Int = 32) {
    self.level = level
    self.functions = functions
    self.recentEvents = recentEvents
  }
}

/// How a call's callee resolved.
struct CallResolution {
  enum Body: String { case defined = "body", loaded, shim }
  var throughClosure = false
  /// The conformance whose witness table gave the callee.
  var witness: Conformance? = nil
  var body = Body.defined

  var description: String {
    var parts: [String] = []
    if throughClosure { parts.append("closure") }
    if let witness { parts.append("witness \(Tracer.describe(witness))") }
    parts.append(body.rawValue)
    return "[" + parts.joined(separator: ", ") + "]"
  }
}

/// An event kept for the report after a stop, in a compact form: it is
/// recorded at every call and block entry, traced or not, and formatted only
/// when the report is printed.
struct RecentEvent {
  enum Kind {
    case call(CallResolution)
    case enter(block: Int)
    case returned
    case threw
    case yielded
    case resumed
    case unwound
  }
  let step: Int
  let depth: Int
  let kind: Kind
  let function: Function
}

/// Writes the trace to stderr, one event per line, and keeps the recent
/// events. The trace is the same on every run: it never prints a host
/// address (memory blocks are numbered in allocation order).
struct Tracer {
  let level: TraceLevel
  private let functions: Set<String>
  private let capacity: Int
  private var ring: [RecentEvent] = []
  private var next = 0
  /// Memory events of the current instruction, printed after its line.
  var pendingMemory: [String] = []
  /// `isNamed`'s answers.
  private var named: [Function: Bool] = [:]

  init(_ options: TraceOptions) {
    self.level = options.level
    self.functions = Set(options.functions)
    self.capacity = max(0, options.recentEvents)
  }

  var hasFilter: Bool { !functions.isEmpty }

  /// Whether the trace names `function`, by its SIL name or its source
  /// name; worked out once per function.
  mutating func isNamed(_ function: Function) -> Bool {
    if let known = named[function] {
      return known
    }
    var answer = functions.contains(function.name.string)
    if !answer, let decl = function.location.decl as? ValueDecl {
      answer = functions.contains(decl.userFacingName.string)
    }
    named[function] = answer
    return answer
  }

  /// One trace line: the step, then the event indented by call depth.
  func emit(step: Int, depth: Int, _ text: String) {
    debugLog(prefix: false, Tracer.line(step: step, depth: depth, text))
  }

  /// Calls deeper than this are indented as this many, after which the line
  /// shows its depth: a runaway recursion stops at the frame limit, half a
  /// million calls deep, and its recent events would take a megabyte each.
  static let maxIndentedDepth = 64

  static func line(step: Int, depth: Int, _ text: String) -> String {
    // The step in seven columns, and always one space before the event.
    var stepText = "#\(step) "
    while stepText.count < 7 { stepText += " " }
    let indent = String(repeating: "  ", count: min(max(0, depth), maxIndentedDepth))
    return stepText + indent + (depth > maxIndentedDepth ? "(depth \(depth)) " : "") + text
  }

  mutating func record(_ event: RecentEvent) {
    if capacity == 0 { return }
    if ring.count < capacity {
      ring.append(event)
    } else {
      ring[next] = event
    }
    next = (next + 1) % capacity
  }

  /// The recent events, oldest first, as trace lines.
  func recentLines() -> [String] {
    let ordered = ring.count < capacity ? ring : Array(ring[next...] + ring[..<next])
    return ordered.map { event in
      let name = Tracer.name(of: event.function)
      let text: String
      switch event.kind {
      case .call(let resolution): text = "call \(name) \(resolution.description)"
      case .enter(let block): text = "bb\(block) in \(name)"
      case .returned: text = "return \(name)"
      case .threw: text = "throw \(name)"
      case .yielded: text = "yield \(name)"
      case .resumed: text = "resume \(name)"
      case .unwound: text = "unwind \(name)"
      }
      return Tracer.line(step: event.step, depth: event.depth, text)
    }
  }

  // MARK: - Formatting

  /// The declaration's base name if the function has one, such as `'fib'`,
  /// otherwise its SIL name.
  static func name(of function: Function) -> String {
    if let decl = function.location.decl as? ValueDecl {
      return "'\(decl.userFacingName)'"
    }
    return "@\(function.name)"
  }

  static let maxDepth = 3
  static let maxElements = 8
  static let maxBytes = 32

  /// A value, bounded: depth 3, 8 elements per aggregate, 32 bytes per byte
  /// leaf, each with `...` where it is cut.
  static func format(_ value: InterpValue, depth: Int = 0) -> String {
    switch value {
    case .int(let i):
      return i.width == 1 ? String(i.bits) : String(i.signed)
    case .float(let f):
      return String(f.double)
    case .aggregate(let fields):
      if depth >= maxDepth { return "(...)" }
      var parts = fields.prefix(maxElements).map { format($0, depth: depth + 1) }
      if fields.count > maxElements { parts.append("...") }
      return "(" + parts.joined(separator: ", ") + ")"
    case .enumCase(let index, let payload):
      guard let payload else { return "case \(index)" }
      if depth >= maxDepth { return "case \(index)(...)" }
      return "case \(index)(\(format(payload, depth: depth + 1)))"
    case .function(let f):
      return "@\(f.name)"
    case .closure(let c):
      if depth >= maxDepth { return "closure of ... capturing \(c.captured.count)" }
      return "closure of \(format(c.callee, depth: depth + 1)) capturing \(c.captured.count)"
    case .witness(let f, _):
      return "witness @\(f.name)"
    case .metatype(let t):
      // The type is the metatype's own, such as `@thick Int.Type`.
      return t.printedName
    case .address(let a):
      return format(a)
    case .rawPointer(let p):
      return "\(format(p.address))+\(p.byteOffset)"
    case .pointerWord(let p):
      return "word(\(format(p.address))+\(p.byteOffset))"
    case .bytes(let bytes):
      let shown = quoted(bytes.prefix(maxBytes))
      return bytes.count > maxBytes ? shown + "..." : shown
    case .coroutine:
      return "<coroutine>"
    case .opaque(let what):
      return "<\(what)>"
    case .uninitialized:
      return "<uninitialized>"
    }
  }

  /// A conformance as `<type>: <protocol>`.
  static func describe(_ conformance: Conformance) -> String {
    let proto = conformance.protocol.name.string
    return conformance.isConcrete ? "\(conformance.type.printedName): \(proto)" : "abstract: \(proto)"
  }

  static func format(_ address: Address) -> String {
    "#\(address.block.id)" + address.path.map { $0.description }.joined()
  }

  /// Bytes as a string literal: printable ASCII as is, the rest escaped.
  static func quoted(_ bytes: some Sequence<UInt8>) -> String {
    var text = "\""
    for byte in bytes {
      switch byte {
      case UInt8(ascii: "\n"): text += "\\n"
      case UInt8(ascii: "\t"): text += "\\t"
      case UInt8(ascii: "\""): text += "\\\""
      case UInt8(ascii: "\\"): text += "\\\\"
      case 0x20..<0x7f: text.unicodeScalars.append(Unicode.Scalar(byte))
      default: text += "\\u{" + String(byte, radix: 16) + "}"
      }
    }
    return text + "\""
  }
}
