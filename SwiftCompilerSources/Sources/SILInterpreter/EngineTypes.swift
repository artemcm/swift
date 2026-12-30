//===--- EngineTypes.swift - Types in an activation -----------------------===//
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
  /// A bit cast of `value`: the result's tree, each leaf read from the
  /// operand's leaf that `BitCast` matched it with.
  func bitCast(_ value: InterpValue, to result: BitCast) throws -> InterpValue {
    switch result {
    case .aggregate(let parts):
      return .aggregate(try parts.map { try bitCast(value, to: $0) })
    case .leaf(let path, let read, let type):
      var leaf = value
      for index in path {
        guard case .aggregate(let fields) = leaf, fields.indices.contains(index) else {
          throw limitation("bit cast of \(value), whose fields are not known")
        }
        leaf = fields[index]
      }
      switch (read, leaf) {
      case (.same, _):
        return leaf
      case (.asFloat(let width), .int(let integer)):
        return .float(FloatValue(bits: integer.bits, width: width))
      case (.asInteger(let width), .float(let float)):
        return .int(IntValue(bits: float.bits, width: width))
      default:
        // A pointer word read as a float, or a value the interpreter cannot
        // look into.
        throw limitation("bit cast of \(leaf) to \(type.printedName)")
      }
    }
  }

  /// Stops the run if memory for `type`, in the frame's generic context,
  /// would hold a C++ value whose copies, moves, and destroys run C++ code
  /// (`Decoder.cxxValue`). Cached per function, type and substitutions.
  mutating func checkCxxValues(_ type: CanonicalType?, in frame: Frame) throws {
    guard let type else {
      return
    }
    let found = Self.frameType(type, in: frame, cache: &cxxValues) { lowered in
      Decoder.cxxValue(in: lowered, frame.code.function).map { CxxValue(value: $0, holder: lowered.canonicalType) }
    }
    if let found {
      let holds = found.value == found.holder ? "" : " (\(found.holder.printedName) holds one)"
      throw limitation("C++ code copies, moves, and destroys values of C++ type \(found.value.printedName), "
                       + "and the interpreter does not run C++ code\(holds)")
    }
  }

  /// What `compute` makes of `type` in the frame's generic context, lowered
  /// (maximally abstracted, if so asked), from `cache` if it holds the answer
  /// for the frame's function, type, and substitutions.
  static func frameType<T>(_ type: CanonicalType, in frame: Frame, cache: inout [FrameTypeKey: T],
                                   maximallyAbstracted: Bool = false, _ compute: (SIL.`Type`) -> T) -> T {
    let key = FrameTypeKey(function: frame.code.function, type: type, substitutions: frame.substitutions)
    if let known = cache[key] {
      return known
    }
    let answer = compute(frame.substitute(type).loweredType(in: frame.code.function,
                                                            maximallyAbstracted: maximallyAbstracted))
    cache[key] = answer
    return answer
  }

  /// `type`, the type of a SIL value, in the frame's activation, as a lowered
  /// type. A substitution's replacement is a formal type (`Int.Type`, not
  /// `@thick Int.Type`), so the result is lowered again, as memory of an
  /// archetype's type holds it (maximally abstracted); lowering leaves a
  /// lowered type as it is.
  mutating func substituteLowered(_ type: CanonicalType, in frame: Frame) -> CanonicalType {
    frame.substitutions.isEmpty
      ? type
      : Self.frameType(type, in: frame, cache: &loweredTypes, maximallyAbstracted: true) { $0.canonicalType }
  }

  /// The runtime tag of an enum value, which compiled code's `getEnumTag`
  /// returns. IRGen numbers the cases (payload cases first, where an empty
  /// trivial payload or an unavailable case counts as no payload), so the
  /// host asks it rather than repeating its rules. (A SIL case index counts
  /// all cases in declaration order.)
  mutating func enumTag(of source: InterpValue, type: CanonicalType, _ frame: Frame) throws -> InterpValue {
    var value = source
    if case .address(let a) = value { value = try Memory.read(a) }
    guard case .enumCase(let caseIndex, _) = value else {
      throw limitation("getEnumTag of \(value)")
    }
    let key = TypeQueryKey(site: ObjectIdentifier(frame.currentInstruction), substitutions: frame.substitutions,
                           caseIndex: caseIndex)
    let tag = try typeQuery(key,
                            else: "the runtime tag of case \(caseIndex) of \(frame.substitute(type).printedName) is not known") { host in
      host.enumTag(ofCase: caseIndex, in: frame.substitute(type).loweredType(in: frame.code.function))
    }
    return .int(IntValue(bits: UInt64(tag), width: 32))
  }

  /// The cached answer to a type query, or the host's answer cached, or a
  /// stop with `message` if the host has none.
  mutating func typeQuery(_ key: TypeQueryKey, else message: @autoclosure () -> String,
                                  _ answer: (Host) -> Int?) throws -> Int {
    if let known = typeQueries[key] {
      return known
    }
    guard let value = answer(host) else {
      // stop-coverage: passes on the message of a typeQuery call, each listed at its own site
      throw limitation(message())
    }
    typeQueries[key] = value
    return value
  }
}

/// A type in one function, with the generic arguments of one activation.
struct FrameTypeKey: Hashable {
  let function: Function
  let type: CanonicalType
  let substitutions: SubstitutionMap
}

/// The C++ type of a value that memory of type `holder` would hold
/// (`Decoder.cxxValue`).
struct CxxValue {
  let value: CanonicalType
  let holder: CanonicalType
}

/// A layout or enum-tag query at one instruction, in one activation's generic
/// arguments (and for an enum tag, of one case).
struct TypeQueryKey: Hashable {
  let site: ObjectIdentifier
  let substitutions: SubstitutionMap
  var caseIndex = 0
}
