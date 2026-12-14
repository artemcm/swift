// `Node` stores both `Settings` (inline) and a reference to `Link` (a class
// storing `Node`), creating a type reference cycle `Node -> Link -> Node`.
// Adding a private stored property to `Settings` grows `Node`, so two-hop
// users (`Third.swift` and `client-Use`) must recompile without cycle
// divergence during layout traversal. Today both skip recompiling.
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
// RUN:   -o %t/before-module/A.swiftmodule %t/Graph.swift %t/Third.swift \
// RUN:   %t/before/Stored.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Graph.swift %t/Third.swift \
// RUN:   %t/after/Stored.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. `Graph.swift` recompiles in the first
// wave, so it is compiled against the new sources too.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Stored.swift %t/Graph.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Stored.swift %t/Graph.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Graph.swift %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Graph.swift %t/Third.swift %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Graph.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Graph.swift %t/Third.swift %t/after/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Graph-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Stored-before.swiftdeps %t/Stored-after.swiftdeps \
// RUN:   --edit %t/Graph.swiftdeps %t/Graph-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Graph.swift
public final class Link {
  public var node: Node
  public init(_ n: Node) { self.node = n }
}
public struct Node {
  public var settings: Settings
  public var next: Link?
  public init(_ s: Settings, _ next: Link? = nil) {
    self.settings = s
    self.next = next
  }
}
//--- Third.swift
func third() -> Int { MemoryLayout<Node>.size }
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
func use() -> Int { MemoryLayout<Node>.size }
