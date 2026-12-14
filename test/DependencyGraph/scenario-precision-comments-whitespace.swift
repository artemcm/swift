// Adding comments and whitespace at file scope and inside a type body (without
// changing any source tokens) must not recompile any other file inside or
// across modules. This guards baseline comment/whitespace insensitivity.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Use.swift %t/before/Defs.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Use.swift %t/after/Defs.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other file is compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Defs.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Defs-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Defs.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Defs-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Use.swift %t/before/Defs.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Defs-before.swiftdeps %t/Defs-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: skip
// INTRA: {{^}}Use: skip

//--- Use.swift
func use(_ s: S) -> Int { s.x }
//--- before/Defs.swift
public struct S {
  public var x = 1
  public init() {}
}
//--- after/Defs.swift
// Added file-scope comment.

public struct S {
  // Added body comment.
  public var x = 1

  public init() {}
}
//--- client/Use.swift
import A
func use(_ s: S) -> Int { s.x }
