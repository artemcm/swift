// `Container` stores `Box<Settings>`, where `Settings` is a generic type
// argument rather than the direct field nominal. Adding a private stored
// property to `Settings` changes the size of `Container`, so two-hop users
// (`Third.swift` and `client-Use`) must recompile. This ensures layout
// tracking walks generic arguments of stored properties. Today both skip.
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
// RUN:   -o %t/before-module/A.swiftmodule %t/Box.swift %t/Container.swift \
// RUN:   %t/Third.swift %t/before/Stored.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Box.swift %t/Container.swift \
// RUN:   %t/Third.swift %t/after/Stored.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. `Container.swift` recompiles in the
// first wave, so it is compiled against the new sources too.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Stored.swift %t/Box.swift %t/Container.swift \
// RUN:   %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Stored.swift %t/Box.swift %t/Container.swift \
// RUN:   %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Box.swift %t/Container.swift \
// RUN:   %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Container.swift %t/Box.swift %t/Third.swift \
// RUN:   %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Container.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Container.swift %t/Box.swift %t/Third.swift \
// RUN:   %t/after/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Container-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Stored-before.swiftdeps %t/Stored-after.swiftdeps \
// RUN:   --edit %t/Container.swiftdeps %t/Container-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Box.swift
public struct Box<T> {
  public var value: T
  public init(_ v: T) { self.value = v }
}
//--- Container.swift
public struct Container {
  public var b: Box<Settings>
  public init(_ s: Settings) { self.b = Box(s) }
}
//--- Third.swift
func third() -> Int { MemoryLayout<Container>.size }
//--- before/Stored.swift
public struct Settings {
  public var a = 0
  public init() {}
}
//--- after/Stored.swift
public struct Settings {
  public var a = 0
  private var b = 0
  public init() {}
}
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Container>.size }
