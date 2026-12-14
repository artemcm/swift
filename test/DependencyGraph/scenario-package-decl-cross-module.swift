// Modules in the same package can call each other's `package` declarations.
// Editing a `package` function's signature in module A must recompile a
// same-package client in module B. Today only `Node 0` invalidates the client;
// this guards against excluding `package` declarations from module-graph
// fingerprints.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with -package-name MyPkg.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -package-name MyPkg \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Other.swift %t/before/Pkg.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -package-name MyPkg \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Other.swift %t/after/Pkg.swift
// RUN: %target-swift-frontend -typecheck -module-name B -package-name MyPkg \
// RUN:   -I %t/before-module -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- Other.swift
public func pub() -> Int { 0 }
//--- before/Pkg.swift
package func pkgHelper() -> Int { 1 }
//--- after/Pkg.swift
package func pkgHelper() -> Int8 { 1 }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout.size(ofValue: pkgHelper()) }
