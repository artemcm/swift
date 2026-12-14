// `Third.swift` and the client use only `Sub`, which inherits from fragile
// `Base` in another file. Adding a private stored property to `Base` shifts
// field offsets in `Sub`, so both must recompile. Unlike struct composition,
// `SuperclassTypeRequest` records `nominal(Base)` directly in users of `Sub`,
// so both recompile today without needing `Node 0`. This test guards that
// mechanism.
// Contrast with scenario-stored-property-layout-two-hops.swift.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Sub.swift %t/Third.swift \
// RUN:   %t/before/Base.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Sub.swift %t/Third.swift \
// RUN:   %t/after/Base.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Base.swift %t/Sub.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Base-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Base.swift %t/Sub.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Base-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Sub.swift %t/before/Base.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Base-before.swiftdeps %t/Base-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Sub.swift
public class Sub: Base {
  public var c: Int = 0
  public override init() { super.init() }
}
//--- Third.swift
public func readC(_ s: Sub) -> Int { s.c }
//--- before/Base.swift
public class Base {
  public var a: Int = 0
  public init() {}
}
//--- after/Base.swift
public class Base {
  public var a: Int = 0
  private var b: Int = 0
  public init() {}
}
//--- client/Use.swift
import A
public func readC(_ s: Sub) -> Int { s.c }
