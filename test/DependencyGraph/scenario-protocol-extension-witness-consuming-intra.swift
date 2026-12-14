// Inside a module, changing a protocol-extension `makeIterator()` method to
// `consuming` recompiles callers that use a `for-in` loop on a conforming type
// `BoxSeq`, because the extension's key embeds its body fingerprint (`USR@fp`)
// and rotates on the edit. This test guards that mechanism.
// Contrast with scenario-protocol-extension-witness-consuming.swift.
// rdar://190894514.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Ext.swift %t/Types.swift %t/Caller.swift \
// RUN:   -emit-reference-dependencies-path %t/Ext-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Ext.swift %t/Types.swift %t/Caller.swift \
// RUN:   -emit-reference-dependencies-path %t/Ext-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Caller.swift %t/Types.swift %t/before/Ext.swift \
// RUN:   -emit-reference-dependencies-path %t/Caller.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Ext-before.swiftdeps %t/Ext-after.swiftdeps \
// RUN:   --users %t/Caller.swiftdeps | %FileCheck --check-prefix=INTRA %s

// INTRA: {{^}}Caller: recompile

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
//--- Caller.swift
public func sum(_ s: BoxSeq) -> Int {
  var total = 0
  for x in s { total += x }
  return total
}
