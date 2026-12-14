// The C++ parser and experimental `ParserASTGen` must produce identical
// fingerprints for the same source file so incremental invalidation does not
// drift between parsers. Integrating an ASTGen `.swiftdeps` against a C++
// `.swiftdeps` for the same unchanged source must invalidate nothing. Today
// ASTGen diverges on type bodies and closure control-flow blocks.
// REQUIRES: swift_feature_ParserASTGen
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Corpus.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Corpus-cpp.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/Corpus.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Corpus-astgen.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Use.swift %t/Corpus.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Corpus-cpp.swiftdeps %t/Corpus-astgen.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=PARITY %s

// PARITY: {{^}}Use: skip

//--- Corpus.swift
public struct S {
  public var a: Int = 1
  public func f() -> Int { 2 }
}
public let g = {
  if true { return 1 } else { return 2 }
}()
//--- Use.swift
func use(_ s: S) -> Int { s.a + g }
