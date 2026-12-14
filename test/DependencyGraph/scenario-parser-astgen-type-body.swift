// Under the experimental `ParserASTGen` parser, adding a stored property to
// `Settings` must recompile its users, both inside the module and across
// modules. Today `generateFingerprint(declGroup:)` skips children of
// `MemberBlockSyntax` and produces a constant empty body fingerprint for every
// nominal, so edits inside a type body never invalidate users.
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
// RUN:   %t/before/Settings.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Use.swift \
// RUN:   %t/after/Settings.swift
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
// RUN:   -primary-file %t/before/Settings.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Settings-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/after/Settings.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Settings-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-experimental-feature ParserASTGen \
// RUN:   -primary-file %t/Use.swift %t/before/Settings.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Settings-before.swiftdeps %t/Settings-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Use: recompile

//--- before/Settings.swift
public struct Settings {
  public var a = 0
  public init() {}
}
//--- after/Settings.swift
public struct Settings {
  public var a = 0
  private var b = 0
  public init() {}
}
//--- Use.swift
func use() -> Int { MemoryLayout<Settings>.size }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Settings>.size }
