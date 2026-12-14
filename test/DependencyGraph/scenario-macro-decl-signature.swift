// Editing a macro declaration's signature must recompile files that expand it.
// Today `DeclFinder::topValues` omits `MacroDecl`, so neither `.swiftdeps` nor
// the module graph provides a node for `MyMac`, and clients skip recompiling.
// REQUIRES: swift_swift_parser
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %host-build-swift -emit-library \
// RUN:   -o %t/%target-library-name(TestMacros) -module-name=TestMacros \
// RUN:   %t/Plugin.swift -g -no-toolchain-stdlib-rpath

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -o %t/before-module/A.swiftmodule %t/before/Macros.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -o %t/after-module/A.swiftmodule %t/after/Macros.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other file is compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -primary-file %t/before/Macros.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Macros-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -primary-file %t/after/Macros.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Macros-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -load-plugin-library %t/%target-library-name(TestMacros) \
// RUN:   -primary-file %t/Use.swift %t/before/Macros.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Macros-before.swiftdeps %t/Macros-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Use: recompile

//--- Plugin.swift
import SwiftSyntax
import SwiftSyntaxMacros

public struct ConstMacro: ExpressionMacro {
  public static func expansion(
    of node: some FreestandingMacroExpansionSyntax,
    in context: some MacroExpansionContext
  ) -> ExprSyntax {
    return "0"
  }
}
//--- before/Macros.swift
@freestanding(expression)
public macro MyMac() -> Int =
  #externalMacro(module: "TestMacros", type: "ConstMacro")
//--- after/Macros.swift
@freestanding(expression)
public macro MyMac() -> Int8 =
  #externalMacro(module: "TestMacros", type: "ConstMacro")
//--- Use.swift
func use() -> Int { MemoryLayout.size(ofValue: #MyMac()) }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout.size(ofValue: #MyMac()) }
