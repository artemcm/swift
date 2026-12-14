// Changing a protocol-extension `makeIterator()` method to `consuming` alters
// its ABI from `@in_guaranteed` to `@in` without changing the mangled symbol
// name. A downstream client running `for x in s` on a concrete conforming type
// `BoxSeq` must recompile, or it links against the new callee and over-releases
// `self` at run time. Today the client records no dependency on `MySeq` and
// skips recompiling.
// Contrast with scenario-protocol-extension-witness-consuming-intra.swift.
// rdar://190894514.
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
// RUN:   -o %t/before-module/A.swiftmodule %t/Types.swift %t/before/Ext.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Types.swift %t/after/Ext.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- Types.swift
public protocol MySeq: Sequence where Element == Int {}
public final class BoxSeq: MySeq {
  public init() {}
}
//--- before/Ext.swift
extension MySeq {
  public func makeIterator() -> IndexingIterator<[Int]> {
    [1, 2, 3].makeIterator()
  }
}
//--- after/Ext.swift
extension MySeq {
  public consuming func makeIterator() -> IndexingIterator<[Int]> {
    [1, 2, 3].makeIterator()
  }
}
//--- client/Use.swift
import A
public func run(_ s: BoxSeq) -> Int {
  var total = 0
  for x in s { total += x }
  return total
}
