// When module A is built with `-enable-private-imports`, downstream files can
// import it with `@_private(sourceFile:)` and observe `private` declarations.
// Editing a `private` function's signature must recompile the `@_private`
// client. Today only `Node 0` invalidates it; this guards against excluding
// `private` declarations from the module graph when `-enable-private-imports`
// is set.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built with -enable-private-imports.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-private-imports \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Other.swift \
// RUN:   %t/before/Secret.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -enable-private-imports \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Other.swift \
// RUN:   %t/after/Secret.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- Other.swift
public func pub() -> Int { 0 }
//--- before/Secret.swift
private func hidden() -> Int { 1 }
//--- after/Secret.swift
private func hidden() -> Int8 { 1 }
//--- client/Use.swift
@_private(sourceFile: "Secret.swift") import A
func use() -> Int { MemoryLayout.size(ofValue: hidden()) }
