// Adding a more specific `@usableFromInline` overload `helper(_: Int)` changes
// which callee `@inlinable public func run()` resolves to, even though `run()`
// itself has unchanged tokens. At `-O`, downstream clients inline `run()` from
// `A.swiftmodule` and call `helper` directly, so `client-Use` must recompile.
// Today only the module's `Node 0` invalidates `client-Use`. This guards
// against dropping `Node 0` arcs on `@inlinable` functions once their own body
// is hashed.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Inl.swift %t/before/Helper.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Inl.swift %t/after/Helper.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- Inl.swift
@inlinable
public func run() -> Int { helper(1) }
//--- before/Helper.swift
@usableFromInline func helper(_ x: Any) -> Int { 1 }
//--- after/Helper.swift
@usableFromInline func helper(_ x: Any) -> Int { 1 }
@usableFromInline func helper(_ x: Int) -> Int { 2 }
//--- client/Use.swift
import A
func use() -> Int { run() }
