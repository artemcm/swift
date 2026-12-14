// When module A is built with `-enable-testing`, downstream test targets can
// import it with `@testable import A` and observe `internal` declarations.
// Editing an `internal` function's signature must recompile the `@testable`
// client. Today only `Node 0` invalidates it; this guards against excluding
// `internal` declarations from the module graph when `-enable-testing` is set.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with -enable-testing.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-testing \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Other.swift \
// RUN:   %t/before/Internal.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-testing \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Other.swift \
// RUN:   %t/after/Internal.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- Other.swift
public func pub() -> Int { 0 }
//--- before/Internal.swift
func secret() -> Int { 1 }
//--- after/Internal.swift
func secret() -> Int8 { 1 }
//--- client/Use.swift
@testable import A
func use() -> Int { MemoryLayout.size(ofValue: secret()) }
