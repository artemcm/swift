// Changing a generic constraint in a type's header (`struct Box<T: P>` to
// `struct Box<T: Q>`) alters which type arguments are valid and changes the
// generic signature, so users of `Box` must recompile. Today the generic
// parameter list sits outside `{ ... }` and is not covered by
// `getBodyFingerprint()`, so only `Node 0` invalidates users.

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
// RUN:   %t/before/Box.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Proto.swift %t/Third.swift \
// RUN:   %t/after/Box.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Box.swift %t/Proto.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Box-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Box.swift %t/Proto.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Box-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Proto.swift %t/before/Box.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Box-before.swiftdeps %t/Box-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Proto.swift
public protocol P {}
public protocol Q {}
public struct Both: P, Q { public init() {} }
//--- Third.swift
func third() -> Int { MemoryLayout<Box<Both>>.size }
//--- before/Box.swift
public struct Box<T: P> {
  public var value: T
  public init(_ value: T) { self.value = value }
}
//--- after/Box.swift
public struct Box<T: Q> {
  public var value: T
  public init(_ value: T) { self.value = value }
}
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Box<Both>>.size }
