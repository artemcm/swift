//===--- EngineDispatch.swift - Witness lookup and substitutions ----------===//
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
  /// The witness for `member` in `conformance`, after substituting the
  /// conformance with the frame's generic arguments.
  mutating func witness(of member: DeclRef, in conformance: Conformance, _ frame: Frame) throws -> InterpValue {
    let key = SiteKey(site: ObjectIdentifier(frame.currentInstruction), substitutions: frame.substitutions)
    if let known = witnesses[key] {
      return known
    }
    let found = try lookUpWitness(of: member, in: frame.substitute(conformance))
    witnesses[key] = found
    return found
  }

  /// `map`, of the call or closure at `site`, with `frame`'s generic
  /// arguments substituted; cached, since substituting asks the AST.
  mutating func substitute(_ map: SubstitutionMap, at site: Instruction, in frame: Frame) -> SubstitutionMap {
    if frame.substitutions.isEmpty || map.isEmpty {
      return map
    }
    let key = SiteKey(site: ObjectIdentifier(site), substitutions: frame.substitutions)
    if let known = substitutedMaps[key] {
      return known
    }
    let substituted = map.substitute(with: frame.substitutions)
    substitutedMaps[key] = substituted
    return substituted
  }

  /// `type` in `frame`'s activation; cached, since substituting asks the AST.
  mutating func substitute(_ type: CanonicalType, in frame: Frame) -> CanonicalType {
    if frame.substitutions.isEmpty {
      return type
    }
    let key = FrameTypeKey(function: frame.code.function, type: type, substitutions: frame.substitutions)
    if let known = substitutedTypes[key] {
      return known
    }
    let substituted = frame.substitute(type)
    substitutedTypes[key] = substituted
    return substituted
  }

  private func lookUpWitness(of member: DeclRef, in concrete: Conformance) throws -> InterpValue {
    guard concrete.isConcrete else {
      throw limitation("witness_method on an abstract conformance: \(Tracer.describe(concrete))")
    }
    // Witness tables belong to root conformances; a specialized conformance
    // such as `Range<Int>: Collection` keeps its substitutions for the call.
    // A table the module has only as a declaration has no entries to look in.
    guard let table = host.loadWitnessTable(for: concrete.rootConformance), table.isDefinition else {
      throw limitation("no witness table for \(Tracer.describe(concrete))")
    }
    for entry in table.entries {
      if case .method(let requirement, let witness) = entry, requirement == member {
        guard let witness else {
          throw limitation("no witness for \(member) in \(Tracer.describe(concrete))")
        }
        return .witness(witness, concrete)
      }
    }
    throw limitation("\(member) is not in the witness table of \(Tracer.describe(concrete))")
  }
}

/// An instruction in one activation's generic arguments, which decide what
/// substituting at the instruction gives.
struct SiteKey: Hashable {
  let site: ObjectIdentifier
  let substitutions: SubstitutionMap
}

struct WitnessSubstitutionsKey: Hashable {
  let site: ObjectIdentifier
  let witness: Function
  let conformance: Conformance
  let original: SubstitutionMap
}
