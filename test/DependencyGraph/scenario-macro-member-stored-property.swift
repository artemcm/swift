// An `@attached(member)` macro on `Host` synthesizes a stored property when
// its attribute argument changes (`@AddFields(false)` to `@AddFields(true)`).
// Because the attribute sits in `Host`'s header outside `{ ... }`, `Host`'s
// own body fingerprint does not change. Direct users currently recompile via
// `Node 0` (guarded here), while two-hop users of a container storing `Host`
// skip recompiling.
// REQUIRES: swift_swift_parser

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %host-build-swift -emit-library \
// RUN:   -o %t/%target-library-name(MemberFieldMacros) \
// RUN:   -module-name=MemberFieldMacros %t/Plugin.swift -g \
// RUN:   -no-toolchain-stdlib-rpath

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -o %t/before-module/A.swiftmodule %t/Macros.swift %t/Use.swift \
// RUN:   %t/before/Host.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -o %t/after-module/A.swiftmodule %t/Macros.swift %t/Use.swift \
// RUN:   %t/after/Host.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -primary-file %t/before/Host.swift %t/Macros.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Host-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -primary-file %t/after/Host.swift %t/Macros.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Host-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(MemberFieldMacros) \
// RUN:   -primary-file %t/Use.swift %t/Macros.swift %t/before/Host.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Host-before.swiftdeps %t/Host-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Use: recompile

//--- Plugin.swift
import SwiftSyntax
import SwiftSyntaxMacros

public struct AddFieldsMacro: MemberMacro {
  public static func expansion(
    of node: AttributeSyntax,
    providingMembersOf declaration: some DeclGroupSyntax,
    conformingTo protocols: [TypeSyntax],
    in context: some MacroExpansionContext
  ) throws -> [DeclSyntax] {
    guard node.description.contains("true") else { return [] }
    return ["private var extra: Int = 0"]
  }
}
//--- Macros.swift
@attached(member, names: named(extra))
public macro AddFields(_ enabled: Bool) =
  #externalMacro(module: "MemberFieldMacros", type: "AddFieldsMacro")
//--- before/Host.swift
@AddFields(false)
public struct Host {
  public var a: Int = 0
  public init() {}
}
//--- after/Host.swift
@AddFields(true)
public struct Host {
  public var a: Int = 0
  public init() {}
}
//--- Use.swift
func use() -> Int { MemoryLayout<Host>.size }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Host>.size }
