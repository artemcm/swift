// `Third.swift` uses only `UsesInferred`, whose stored property `x` infers its
// type from `makeValue()` in another file. Changing `makeValue()`'s return
// type from `Int` to `Int8` changes the size of `UsesInferred`, so
// `Third.swift` must recompile. Today `Types.swift` recompiles in the first
// wave, but its tokens are unchanged so its fingerprints do not change, and no
// second wave reaches `Third.swift`.
// Contrast with scenario-inferred-stored-property.swift.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// The graph of each file in module A. The edited file is compiled before and
// after the edit. `Types.swift` recompiles in the first wave, so it is
// compiled against the new sources too and integrated as a second edit.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Factory.swift %t/Types.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Factory-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Factory.swift %t/Types.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Factory-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Types.swift %t/before/Factory.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Types.swift %t/Third.swift %t/before/Factory.swift \
// RUN:   -emit-reference-dependencies-path %t/Types.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Types.swift %t/Third.swift %t/after/Factory.swift \
// RUN:   -emit-reference-dependencies-path %t/Types-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Factory-before.swiftdeps %t/Factory-after.swiftdeps \
// RUN:   --edit %t/Types.swiftdeps %t/Types-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// INTRA: {{^}}Third: recompile

//--- Types.swift
public struct UsesInferred {
  public var x = makeValue()
  public init() {}
}
//--- Third.swift
func third() -> Int { MemoryLayout<UsesInferred>.size }
//--- before/Factory.swift
public func makeValue() -> Int { 0 }
//--- after/Factory.swift
public func makeValue() -> Int8 { 0 }
