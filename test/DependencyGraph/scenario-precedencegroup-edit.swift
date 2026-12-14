// Changing a `precedencegroup`'s associativity alters how expressions using
// operators in that group parse (`10 +++ 5 +++ 2`), so callers must recompile.
// Today `PrecedenceGroupDecl` nodes have no fingerprint and rely on `Node 0`.
// This guards precedence-group edits before `Node 0` arcs are removed.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/OpImpl.swift %t/Use.swift \
// RUN:   %t/before/Prec.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/OpImpl.swift %t/Use.swift \
// RUN:   %t/after/Prec.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Prec.swift %t/OpImpl.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Prec-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Prec.swift %t/OpImpl.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/Prec-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Use.swift %t/OpImpl.swift %t/before/Prec.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Prec-before.swiftdeps %t/Prec-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Use: recompile

//--- OpImpl.swift
public func +++ (lhs: Int, rhs: Int) -> Int { lhs - rhs }
//--- Use.swift
public func compute() -> Int { 10 +++ 5 +++ 2 }
//--- before/Prec.swift
precedencegroup CustomPrec {
  associativity: left
}
infix operator +++: CustomPrec
//--- after/Prec.swift
precedencegroup CustomPrec {
  associativity: right
}
infix operator +++: CustomPrec
//--- client/Use.swift
import A
public func compute() -> Int { 10 +++ 5 +++ 2 }
