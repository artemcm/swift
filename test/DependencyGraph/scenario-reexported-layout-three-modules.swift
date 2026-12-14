// 3-module `@_exported import` chain: `Lib` defines `Settings`, `Mid`
// re-exports `Lib` and defines `StoresSettings`, and `App` imports only `Mid`
// and uses `StoresSettings`. Adding a private stored property to `Settings`
// grows `StoresSettings`, so `AppContainer` must recompile. Today even if
// `Mid` is re-emitted against the new `Lib`, `Mid`'s tokens are unchanged and
// `AppContainer` skips recompiling.
// Contrast with scenario-reexported-direct-user.swift.
// rdar://178535430.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Build Lib before and after the edit, and Mid before and after Lib changes.
// RUN: %empty-directory(%t/lib-before)
// RUN: %empty-directory(%t/lib-after)
// RUN: %empty-directory(%t/mid-before)
// RUN: %empty-directory(%t/mid-after)
// RUN: %target-swift-frontend -emit-module -module-name Lib -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/lib-before/Lib.swiftmodule %t/before/Lib.swift
// RUN: %target-swift-frontend -emit-module -module-name Lib -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/lib-after/Lib.swiftmodule %t/after/Lib.swift
// RUN: %target-swift-frontend -emit-module -module-name Mid -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -I %t/lib-before -o %t/mid-before/Mid.swiftmodule %t/Mid.swift
// RUN: %target-swift-frontend -emit-module -module-name Mid -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -I %t/lib-after -o %t/mid-after/Mid.swiftmodule %t/Mid.swift
// RUN: %target-swift-frontend -typecheck -module-name App \
// RUN:   -I %t/lib-before -I %t/mid-before \
// RUN:   -primary-file %t/app/AppContainer.swift \
// RUN:   -emit-reference-dependencies-path %t/AppContainer.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/lib-before/Lib.swiftmodule %t/lib-after/Lib.swiftmodule \
// RUN:   --edit %t/mid-before/Mid.swiftmodule %t/mid-after/Mid.swiftmodule \
// RUN:   --users %t/AppContainer.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}AppContainer: recompile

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
public struct StoresSettings {
  public var settings = Settings()
  public init() {}
}
//--- app/AppContainer.swift
import Mid
func use() -> Int { MemoryLayout<StoresSettings>.size }
