// Two files in module A both define top-level overloads named `collide`, which
// share one `topLevel(collide)` key in the module graph. Editing one overload's
// return type must still recompile callers inside and across modules. Today
// only `Node 0` invalidates them; this guards against naive arc removal
// dropping `Node 0` when key collisions erase fingerprints to `nil`.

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
public func collide(_ x: String) -> String { x }
//--- Third.swift
func third() -> Int { MemoryLayout.size(ofValue: collide(1)) }
//--- before/Edited.swift
public func collide(_ x: Int) -> Int { x }
//--- after/Edited.swift
public func collide(_ x: Int) -> Int8 { Int8(x) }
//--- client/Use.swift
import A
func use() -> Int { MemoryLayout.size(ofValue: collide(1)) }
