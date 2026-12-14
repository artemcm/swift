// Editing the body of an `@inlinable` method inside a struct or an extension
// must recompile client files that call it, because they may have inlined the
// old body. Today `parseAbstractFunctionBody` skips the method body so neither
// the type's body fingerprint nor the extension's key changes, and clients skip
// recompiling.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client files are compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/before/S.swift \
// RUN:   %t/before/Ext.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/after/S.swift %t/after/Ext.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/UseMethod.swift \
// RUN:   -emit-reference-dependencies-path %t/client-UseMethod.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/UseExt.swift \
// RUN:   -emit-reference-dependencies-path %t/client-UseExt.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-UseMethod.swiftdeps %t/client-UseExt.swiftdeps \
// RUN:   | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-UseMethod: recompile
// CROSS: {{^}}client-UseExt: recompile

//--- before/S.swift
public struct S {
  public init() {}
  @inlinable public func m() -> Int { 1 }
}
//--- after/S.swift
public struct S {
  public init() {}
  @inlinable public func m() -> Int { 2 }
}
//--- before/Ext.swift
extension S {
  @inlinable public func e() -> Int { 1 }
}
//--- after/Ext.swift
extension S {
  @inlinable public func e() -> Int { 2 }
}
//--- client/UseMethod.swift
import A
func use(_ s: S) -> Int { s.m() }
//--- client/UseExt.swift
import A
func use(_ s: S) -> Int { s.e() }
