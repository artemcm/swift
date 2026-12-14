// Changing the generic `where` clause on a conditional conformance
// (`extension Box: R where T: Q` to `where T: P`) changes which overload
// `pick(Box<X>())` resolves to, so callers must recompile. Today the `where`
// clause sits in the extension header outside `{ ... }`, so only `Node 0`
// invalidates callers. This guards conditional-conformance `where` clauses
// before `Node 0` arcs are removed.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Proto.swift %t/Third.swift \
// RUN:   %t/before/Cond.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Proto.swift %t/Third.swift \
// RUN:   %t/after/Cond.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Cond.swift %t/Proto.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Cond-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Cond.swift %t/Proto.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Cond-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Proto.swift %t/before/Cond.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Cond-before.swiftdeps %t/Cond-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Proto.swift
public protocol P {}
public protocol Q {}
public protocol R {}
public struct X: P { public init() {} }
public struct Box<T> { public init() {} }
public func pick<U>(_ x: U) -> Int { 1 }
public func pick<U: R>(_ x: U) -> Int { 2 }
//--- Third.swift
func third() -> Int { pick(Box<X>()) }
//--- before/Cond.swift
extension Box: R where T: Q {}
//--- after/Cond.swift
extension Box: R where T: P {}
//--- client/Use.swift
import A
func use() -> Int { pick(Box<X>()) }
