// Reordering input source files passed to `-emit-module` (including files with
// same-named overloads and multiple extensions on the same type) must produce
// identical fingerprints and invalidate no downstream clients. This guards
// order-independent aggregation when per-key fingerprinting is introduced.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A built with F1 before F2, and with F2 before F1.
// RUN: %empty-directory(%t/order1)
// RUN: %empty-directory(%t/order2)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/order1/A.swiftmodule %t/F1.swift %t/F2.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/order2/A.swiftmodule %t/F2.swift %t/F1.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/order1 \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/order1/A.swiftmodule %t/order2/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: skip

//--- F1.swift
public struct S1 {
  public var a = 1
  public init() {}
}
public func ov(_ x: Int) -> Int { x }
extension S1 {
  public func e1() -> Int { 1 }
}
//--- F2.swift
public struct S2 {
  public var b = 2
  public init() {}
}
public func ov(_ x: String) -> String { x }
extension S1 {
  public func e2() -> Int { 2 }
}
//--- client/Use.swift
import A
func use(_ s: S1) -> Int { s.e1() + s.e2() + ov(1) }
