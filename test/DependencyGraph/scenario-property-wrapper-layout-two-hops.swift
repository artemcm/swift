// `Host` stores a property wrapped with `@MyBox` (synthesized storage
// `_x: MyBox<Int>`). Adding a private stored property to `MyBox` in another
// file grows `Host`, so two-hop users (`Third.swift` and `client-Use`) must
// recompile. Today both skip recompiling.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Host.swift %t/Third.swift \
// RUN:   %t/before/Box.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Host.swift %t/Third.swift \
// RUN:   %t/after/Box.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. `Host.swift` recompiles in the first
// wave, so it is compiled against the new sources too.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Box.swift %t/Host.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Box-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Box.swift %t/Host.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Box-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Host.swift %t/before/Box.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Host.swift %t/Third.swift %t/before/Box.swift \
// RUN:   -emit-reference-dependencies-path %t/Host.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Host.swift %t/Third.swift %t/after/Box.swift \
// RUN:   -emit-reference-dependencies-path %t/Host-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Box-before.swiftdeps %t/Box-after.swiftdeps \
// RUN:   --edit %t/Host.swiftdeps %t/Host-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Host.swift
public struct Host {
  @MyBox public var x: Int = 0
  public init() {}
}
//--- Third.swift
func third() -> Int { MemoryLayout<Host>.size }
//--- before/Box.swift
@propertyWrapper
public struct MyBox<Value> {
  public var wrappedValue: Value
  public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
//--- after/Box.swift
@propertyWrapper
public struct MyBox<Value> {
  public var wrappedValue: Value
  private var pad: Int = 0
  public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Host>.size }
