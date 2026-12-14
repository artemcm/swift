// The C++ parser and experimental `ParserASTGen` must produce identical
// `-dump-interface-hash` values for the same file, including closures with
// control-flow blocks inside top-level initializers. Today ASTGen skips
// `CodeBlockSyntax` inside initializer closures and diverges.
// REQUIRES: swift_feature_ParserASTGen
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -primary-file %t/Corpus.swift 2> %t/cpp.hash
// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/Corpus.swift 2> %t/astgen.hash
// RUN: cmp %t/cpp.hash %t/astgen.hash

//--- Corpus.swift
public struct S {
  public var a: Int = 1
  public func f() -> Int { 2 }
}
public let g = {
  if true { return 1 } else { return 2 }
}()
