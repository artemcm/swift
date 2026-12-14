// `Holder` is an enum whose associated-value payload stores `Settings` from
// another file. Adding a private stored property to `Settings` changes the
// size of `Holder`, so two-hop users (`Third.swift` and `client-Use`) must
// recompile. Today both skip recompiling.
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
// RUN:   -o %t/before-module/A.swiftmodule %t/Holder.swift %t/Third.swift \
// RUN:   %t/before/Stored.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Holder.swift %t/Third.swift \
// RUN:   %t/after/Stored.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. `Holder.swift` recompiles in the first
// wave, so it is compiled against the new sources too.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Stored.swift %t/Holder.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Stored.swift %t/Holder.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Stored-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Holder.swift %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Holder.swift %t/Third.swift %t/before/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Holder.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Holder.swift %t/Third.swift %t/after/Stored.swift \
// RUN:   -emit-reference-dependencies-path %t/Holder-after.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Stored-before.swiftdeps %t/Stored-after.swiftdeps \
// RUN:   --edit %t/Holder.swiftdeps %t/Holder-after.swiftdeps --users \
// RUN:   %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Holder.swift
public enum Holder {
  case one(Settings)
  case none
}
//--- Third.swift
func third() -> Int { MemoryLayout<Holder>.size }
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
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout<Holder>.size }
