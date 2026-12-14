// Under the experimental `ParserASTGen` parser, changing the inferred type of
// a public global initialized by an immediately-invoked closure with control
// flow must recompile its users. Today ASTGen's `Fingerprint.swift` skips
// `CodeBlockSyntax` inside initializer closures, so even the file's `Node 0`
// hash stays unchanged and users skip recompiling.
// REQUIRES: swift_feature_ParserASTGen
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with ParserASTGen.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Use.swift \
// RUN:   %t/before/Global.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Use.swift \
// RUN:   %t/after/Global.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A, built with ParserASTGen.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/before/Global.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Global-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/after/Global.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Global-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/Use.swift %t/before/Global.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Global-before.swiftdeps %t/Global-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Use: recompile

//--- before/Global.swift
public let gv = {
  if true { return Int(1) } else { return Int(2) }
}()
//--- after/Global.swift
public let gv = {
  if true { return Int8(1) } else { return Int8(2) }
}()
//--- Use.swift
func use() -> Int { MemoryLayout.size(ofValue: gv) }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout.size(ofValue: gv) }
