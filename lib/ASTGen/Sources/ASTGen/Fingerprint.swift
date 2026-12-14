//===--- Fingerprint.swift -------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2024 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(RawSyntax)
import SwiftSyntax
import SwiftIfConfig
import ASTBridging

struct Fingerprint: Equatable {
  typealias Core = (UInt64, UInt64)
  var core: Core
  init(core: Core) {
    self.core = core
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    return lhs.core == rhs.core
  }
}

extension StableHasher {
  @inline(__always)
  mutating func combine(text: SyntaxText) {
    let buffer = UnsafeRawBufferPointer(
      start: UnsafeRawPointer(text.baseAddress),
      count: text.count
    )
    self.combine(UInt(truncatingIfNeeded: buffer.count))
    self.combine(bytes: buffer)
    // Null byte separator matching C++ Parser::recordTokenHash.
    self.combine(UInt8(0))
  }
}

private func isPrivateOrFilePrivate(_ modifiers: DeclModifierListSyntax) -> Bool {
  for mod in modifiers {
    switch mod.name.tokenKind {
    case .keyword(.private), .keyword(.fileprivate):
      return true
    default:
      break
    }
  }
  return false
}

private func hasConstOrExternOrSectionAttribute(_ attributes: AttributeListSyntax) -> Bool {
  for elem in attributes {
    guard case .attribute(let attr) = elem,
          let ident = attr.attributeName.as(IdentifierTypeSyntax.self) else {
      continue
    }
    switch ident.name.text {
    case "const", "_const", "_extern", "section", "_transparent":
      return true
    default:
      break
    }
  }
  return false
}

final class FingerprintVisitor: SyntaxVisitor {
  let configuredRegions: ConfiguredRegions
  var hasher: StableHasher

  /// Whether to hash the tokens of function bodies and other code blocks,
  /// rather than skipping them as part of a declaration's own fingerprint.
  var includesBodies = false

  /// Set when hashing a type/extension's own member block so its root
  /// `MemberBlockSyntax` is entered while nested `MemberBlockSyntax`es are
  /// still skipped (matching C++ `Parser::parseDeclList`).
  var rootMemberBlock: Syntax? = nil

  init(configuredRegions: ConfiguredRegions) {
    self.configuredRegions = configuredRegions
    self.hasher = StableHasher()
    super.init(viewMode: .sourceAccurate)
  }

  func finalize() -> Fingerprint {
    Fingerprint(core: hasher.finalize())
  }

  private func recordTokenText(_ text: StaticString) {
    text.withUTF8Buffer { utf8 in
      let raw = UnsafeRawBufferPointer(utf8)
      hasher.combine(UInt(truncatingIfNeeded: raw.count))
      hasher.combine(bytes: raw)
      hasher.combine(UInt8(0))
    }
  }

  /// The fingerprint of a function body: a hash of the tokens the C++ parser
  /// would have consumed for it, i.e., those in active `#if` clauses.
  static func fingerprint(
    ofBody body: some SyntaxProtocol,
    configuredRegions: ConfiguredRegions
  ) -> Fingerprint {
    let visitor = FingerprintVisitor(configuredRegions: configuredRegions)
    visitor.includesBodies = true
    visitor.walk(body)
    return visitor.finalize()
  }

  private func isTopLevelModuleScope(_ node: Syntax) -> Bool {
    guard let codeBlockItem = node.parent?.as(CodeBlockItemSyntax.self),
          let itemList = codeBlockItem.parent?.as(CodeBlockItemListSyntax.self) else {
      return false
    }
    return itemList.parent?.is(SourceFileSyntax.self) == true
  }

  private func isFunctionLikeBody(_ node: CodeBlockSyntax) -> Bool {
    guard let parent = node.parent else { return false }
    return parent.is(FunctionDeclSyntax.self)
      || parent.is(InitializerDeclSyntax.self)
      || parent.is(AccessorDeclSyntax.self)
      || parent.is(DeinitializerDeclSyntax.self)
      || parent.is(AccessorBlockSyntax.self)
  }

  override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
    // C++ Parser::recordTokenHash never hashes EOF or empty tokens.
    if token.tokenKind == .endOfFile || token.rawText.isEmpty {
      return .skipChildren
    }
    hasher.combine(text: token.rawText)
    return .skipChildren
  }

  override func visit(_ node: MemberBlockSyntax) -> SyntaxVisitorContinueKind {
    if includesBodies || Syntax(node) == rootMemberBlock {
      return .visitChildren
    }
    // Match C++ Parser::parseNominalDeclMembers: record '{' '}' and skip body.
    recordTokenText("{")
    recordTokenText("}")
    return .skipChildren
  }

  override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
    if includesBodies {
      return .visitChildren
    }
    // Only skip function/initializer/accessor/deinit bodies — never skip
    // control-flow blocks (`if`/`for`/`while`/`do`/`switch`) inside top-level
    // initializer closures (A8).
    guard isFunctionLikeBody(node) else {
      return .visitChildren
    }
    // Match C++ Parser::parseAbstractFunctionBody: record '{' '}'.
    recordTokenText("{")
    recordTokenText("}")
    return .skipChildren
  }

  override func visit(_ node: InitializerClauseSyntax) -> SyntaxVisitorContinueKind {
    if includesBodies {
      return .visitChildren
    }
    // Photos Stage 1 (rdar://183343273): skip initializer tokens for top-level
    // `private`/`fileprivate` globals with an explicit non-opaque type.
    if let binding = node.parent?.as(PatternBindingSyntax.self),
       let bindingList = binding.parent?.as(PatternBindingListSyntax.self),
       let varDecl = bindingList.parent?.as(VariableDeclSyntax.self),
       isTopLevelModuleScope(Syntax(varDecl)),
       isPrivateOrFilePrivate(varDecl.modifiers),
       !hasConstOrExternOrSectionAttribute(varDecl.attributes),
       let typeAnnotation = binding.typeAnnotation,
       !typeAnnotation.type.is(SomeOrAnyTypeSyntax.self) {
      // Hash '=' (just like C++ consumes tok::equal before pausing hash), skip expr.
      hasher.combine(text: node.equal.rawText)
      return .skipChildren
    }
    return .visitChildren
  }

  override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind {
    if let active = configuredRegions.activeClause(for: node) {
      self.walk(active)
    }
    return .skipChildren
  }
}

@_cdecl("swift_ASTGen_getSourceFileFingerprint")
func getSourceFileFingerprint(
  sourceFilePtr: UnsafeMutableRawPointer,
  ctx: BridgedASTContext
) -> BridgedFingerprint {
  let sourceFile = sourceFilePtr.assumingMemoryBound(to: ExportedSourceFile.self)
  let configuredRegions = sourceFile.pointee.configuredRegions(astContext: ctx)
  let visitor = FingerprintVisitor(configuredRegions: configuredRegions)
  visitor.walk(sourceFile.pointee.syntax)
  return visitor.finalize().bridged
}

extension ASTGenVisitor {
  func generateFingerprint(declGroup node: some DeclGroupSyntax) -> Fingerprint {
    let visitor = FingerprintVisitor(configuredRegions: self.configuredRegions)
    visitor.rootMemberBlock = Syntax(node.memberBlock)
    visitor.walk(node.memberBlock)
    return visitor.finalize()
  }
}
