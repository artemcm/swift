// 3-module `@_exported import` chain: `Lib` defines `Settings`, `Mid`
// re-exports `Lib`, and `App` imports only `Mid` and directly uses `Settings`.
// Adding a private stored property to `Settings` invalidates `AppDirect`
// directly via `Lib`'s nominal fingerprint without needing `Node 0` or a
// rebuild of `Mid`. This guards direct `@_exported` dependency propagation.
// Contrast with scenario-reexported-layout-three-modules.swift.
// rdar://178535430.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %empty-directory(%t/lib-before)
// RUN: %empty-directory(%t/lib-after)
// RUN: %empty-directory(%t/mid)
// RUN: %target-swift-frontend -emit-module -module-name Lib -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/lib-before/Lib.swiftmodule %t/before/Lib.swift
// RUN: %target-swift-frontend -emit-module -module-name Lib -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/lib-after/Lib.swiftmodule %t/after/Lib.swift
// RUN: %target-swift-frontend -emit-module -module-name Mid -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -I %t/lib-before -o %t/mid/Mid.swiftmodule %t/Mid.swift
// RUN: %target-swift-frontend -typecheck -module-name App \
// RUN:   -I %t/lib-before -I %t/mid \
// RUN:   -primary-file %t/app/AppDirect.swift \
// RUN:   -emit-reference-dependencies-path %t/AppDirect.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/lib-before/Lib.swiftmodule %t/lib-after/Lib.swiftmodule \
// RUN:   --users %t/AppDirect.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}AppDirect: recompile

//--- before/Lib.swift
public struct Settings {
  public var a = 0
  public init() {}
}
//--- after/Lib.swift
public struct Settings {
  public var a = 0
  private var b = 0
  public init() {}
}
//--- Mid.swift
@_exported import Lib
//--- app/AppDirect.swift
import Mid
func use() -> Int { MemoryLayout<Settings>.size }
