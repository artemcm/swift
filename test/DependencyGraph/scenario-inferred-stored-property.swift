// Changing the return type of `makeValue()` changes the size of
// `UsesInferred`, whose stored property `x` infers its type from
// `makeValue()`. Both `Types.swift` (inside the module) and `client-Use`
// (across modules) must recompile. Across modules, `UsesInferred`'s own tokens
// do not change, so today only the module's `Node 0` invalidates `client-Use`.
// Contrast with scenario-inferred-stored-property-two-hops.swift.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Types.swift \
// RUN:   %t/before/Factory.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Types.swift \
// RUN:   %t/after/Factory.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other file is compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Factory.swift %t/Types.swift \
// RUN:   -emit-reference-dependencies-path %t/Factory-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Factory.swift %t/Types.swift \
// RUN:   -emit-reference-dependencies-path %t/Factory-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Types.swift %t/before/Factory.swift \
// RUN:   -emit-reference-dependencies-path %t/Types.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Factory-before.swiftdeps %t/Factory-after.swiftdeps \
// RUN:   --users %t/Types.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Types: recompile

//--- Types.swift
public struct UsesInferred {
  public var x = makeValue()
  public init() {}
}
//--- before/Factory.swift
public func makeValue() -> Int { 0 }
//--- after/Factory.swift
public func makeValue() -> Int8 { 0 }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<UsesInferred>.size }
