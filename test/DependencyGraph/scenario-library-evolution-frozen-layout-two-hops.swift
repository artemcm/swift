// Under `-enable-library-evolution`, adding a private stored property to a
// `@frozen` struct still changes the ABI layout of a `@frozen` container
// storing it, so two-hop users (`Third.swift` and `client-Use`) must
// recompile. Today both skip recompiling.
// Contrast with scenario-library-evolution-resilient-container.swift.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with -enable-library-evolution.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Container.swift %t/Third.swift \
// RUN:   %t/before/Stored.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Container.swift %t/Third.swift \
// RUN:   %t/after/Stored.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. `Container.swift` recompiles in the
// first wave, so it is compiled against the new sources too.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -primary-file %t/before/Stored.swift %t/Container.swift \
// RUN:   %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -primary-file %t/after/Stored.swift %t/Container.swift \
// RUN:   %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -primary-file %t/Third.swift %t/Container.swift \
// RUN:   %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -primary-file %t/Container.swift %t/Third.swift \
// RUN:   %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Container.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -enable-library-evolution \
// RUN:   -primary-file %t/Container.swift %t/Third.swift \
// RUN:   %t/after/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Container-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Stored-before.swiftdeps %t/Stored-after.swiftdeps \
// RUN:   --edit %t/Container.swiftdeps %t/Container-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Container.swift
@frozen public struct StoresSettings {
  public var settings: Settings
  public init(_ s: Settings) { self.settings = s }
}
//--- Third.swift
func third() -> Int { MemoryLayout<StoresSettings>.size }
//--- before/Stored.swift
@frozen public struct Settings {
  public var a = 0
  public init() {}
}
//--- after/Stored.swift
@frozen public struct Settings {
  public var a = 0
  private var b = 0
  public init() {}
}
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<StoresSettings>.size }
