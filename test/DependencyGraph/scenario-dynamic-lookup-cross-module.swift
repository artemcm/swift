// Changing the signature of an `@objc` class method called through `AnyObject`
// (`dynamicLookup`) must recompile downstream clients that call it dynamically.
// Today `ModuleDepGraphFactory::addAllDefinedDecls` emits no `dynamicLookup`
// nodes, and editing inside `Host`'s body does not change `Node 0`, so
// `client-Use` skips recompiling.
// Contrast with scenario-dynamic-lookup-intra.swift.
// REQUIRES: objc_interop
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
// RUN:   -o %t/before-module/A.swiftmodule %t/before/ObjCClass.swift
// RUN: %target-swift-frontend -emit-module -module-name A -parse-as-library \
// RUN:   -experimental-skip-non-inlinable-function-bodies-without-types \
// RUN:   -o %t/after-module/A.swiftmodule %t/after/ObjCClass.swift
// RUN: %target-swift-frontend -typecheck -module-name B -I %t/before-module \
// RUN:   -primary-file %t/client/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/client-Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/before-module/A.swiftmodule %t/after-module/A.swiftmodule \
// RUN:   --users %t/client-Use.swiftdeps | %FileCheck --check-prefix=CROSS %s

// CROSS: {{^}}client-Use: recompile

//--- before/ObjCClass.swift
import Foundation
@objc public class Host: NSObject {
  @objc public func dynVal() -> Int { 1 }
}
//--- after/ObjCClass.swift
import Foundation
@objc public class Host: NSObject {
  @objc public func dynVal() -> Int8 { 1 }
}
//--- client/Use.swift
import Foundation
import A
public func callDyn(_ x: AnyObject) -> Int? { x.dynVal?() }
