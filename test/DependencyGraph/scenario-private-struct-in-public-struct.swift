// `Outer` (public) stores a `private struct Secret` declared in the same file.
// Adding a stored property inside `Secret`'s body grows `Outer`, so users of
// `Outer` (`Third.swift` and `client-Use`) must recompile. Because the edit is
// inside `Secret`'s `{ ... }` body, neither `Node 0` nor `Outer`'s body
// fingerprint changes, so both users skip recompiling today.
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
// RUN:   -o %t/before-module/A.swiftmodule %t/Third.swift %t/before/Outer.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Third.swift %t/after/Outer.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other file is compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Outer.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Outer-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Outer.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Outer-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/before/Outer.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Outer-before.swiftdeps %t/Outer-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Third.swift
func third() -> Int { MemoryLayout<Outer>.size }
//--- before/Outer.swift
private struct Secret {
  var a = 0
}
public struct Outer {
  private var s = Secret()
  public init() {}
}
//--- after/Outer.swift
private struct Secret {
  var a = 0
  var b = 0
}
public struct Outer {
  private var s = Secret()
  public init() {}
}
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Outer>.size }
