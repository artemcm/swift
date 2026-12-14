// Adding a default argument to `pick(_: Int, _: Int)` changes which overload
// `pick(1)` resolves to (from `pick(_: Any)` to `pick(_: Int, _: Int = 0)`),
// so callers must recompile. Today only `Node 0` invalidates them; this guards
// that top-level function fingerprints include default-argument presence.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Module A before and after the edit, built like swift-driver's separate
// -emit-module job builds it. A.swiftmodule embeds the module dependency graph.
// The client file is compiled against the old module.
// RUN: %empty-directory(%t/before-module)
// RUN: %empty-directory(%t/after-module)
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/before-module/A.swiftmodule %t/Other.swift %t/Third.swift \
// RUN:   %t/before/Edited.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/Other.swift %t/Third.swift \
// RUN:   %t/after/Edited.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other files are compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/Edited.swift %t/Other.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Edited-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/Edited.swift %t/Other.swift %t/Third.swift \
// RUN:   -emit-reference-dependencies-path %t/Edited-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Third.swift %t/Other.swift %t/before/Edited.swift \
// RUN:   -emit-reference-dependencies-path %t/Third.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/Edited-before.swiftdeps %t/Edited-after.swiftdeps \
// RUN:   --users %t/Third.swiftdeps | %FileCheck --check-prefix=INTRA %s

// CROSS: {{^}}client-Use: recompile
// INTRA: {{^}}Third: recompile

//--- Other.swift
public func pick(_ x: Any) -> Int { 1 }
//--- Third.swift
func third() -> Int { pick(1) }
//--- before/Edited.swift
public func pick(_ x: Int, _ y: Int) -> Int { 2 }
//--- after/Edited.swift
public func pick(_ x: Int, _ y: Int = 0) -> Int { 2 }
//--- client/Use.swift
import A
func use() -> Int { pick(1) }
