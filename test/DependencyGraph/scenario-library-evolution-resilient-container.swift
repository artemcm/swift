// Under `-enable-library-evolution`, non-`@frozen` structs are resilient:
// downstream clients query their size dynamically at run time rather than
// baking in stored layouts. Adding a private stored property to resilient
// `Settings` must NOT force a downstream client using only `StoresSettings` to
// recompile. This guards cross-module precision when layout tracking is added.
// Contrast with scenario-library-evolution-frozen-layout-two-hops.swift.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with -enable-library-evolution.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Container.swift \
// RUN:   %t/before/Stored.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Container.swift \
// RUN:   %t/after/Stored.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/UseContainer.swift \
// RUN:   -emit-reference-dependencies-path %t/client-UseContainer.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-UseContainer.swiftdeps \
// RUN:   | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-UseContainer: skip

//--- Container.swift
public struct StoresSettings {
  public var settings: Settings
  public init(_ s: Settings) { self.settings = s }
}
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
//--- client/UseContainer.swift
import A
func use() -> Int { MemoryLayout<StoresSettings>.size }
