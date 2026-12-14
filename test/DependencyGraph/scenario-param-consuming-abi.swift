// Changing a top-level function parameter from `borrowing` to `consuming`
// changes its calling convention (`@guaranteed` to `@owned`) without changing
// the parameter type, so callers must recompile. Today only `Node 0`
// invalidates callers; this guards ownership modifiers in function
// fingerprints.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Types.swift %t/Third.swift \
// RUN:   %t/before/Take.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Types.swift %t/Third.swift \
// RUN:   %t/after/Take.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Take.swift %t/Types.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Take-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Take.swift %t/Types.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Take-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Types.swift %t/before/Take.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Take-before.swiftdeps %t/Take-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Types.swift
public final class Token {
  public init() {}
}
//--- Third.swift
func third(_ t: Token) { take(t) }
//--- before/Take.swift
public func take(_ t: borrowing Token) {}
//--- after/Take.swift
public func take(_ t: consuming Token) {}
//--- client/Use.swift
import A
func use(_ t: Token) { take(t) }
