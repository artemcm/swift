// Inside a module, changing the signature of an `@objc` method called through
// `AnyObject` (`dynamicLookup`) recompiles its callers without needing
// `Node 0`, because `ObjCClass.swift`'s nominal body fingerprint changes and
// invalidates `Use.swift`. This guards intra-module `dynamicLookup` tracking.
// Contrast with scenario-dynamic-lookup-cross-module.swift.
// REQUIRES: objc_interop

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// The graph of each file in module A. The edited file is compiled before and
// after the edit. The other file is compiled against the old sources.
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/before/ObjCClass.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/ObjCClass-before.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/after/ObjCClass.swift %t/Use.swift \
// RUN:   -emit-reference-dependencies-path %t/ObjCClass-after.swiftdeps
// RUN: %target-swift-frontend -typecheck -module-name A -parse-as-library \
// RUN:   -primary-file %t/Use.swift %t/before/ObjCClass.swift \
// RUN:   -emit-reference-dependencies-path %t/Use.swiftdeps
// RUN: %{python} %S/Inputs/invalidated-files.py %swift-dependency-tool \
// RUN:   --edit %t/ObjCClass-before.swiftdeps %t/ObjCClass-after.swiftdeps \
// RUN:   --users %t/Use.swiftdeps | %FileCheck --check-prefix=INTRA %s

// INTRA: {{^}}Use: recompile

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
//--- Use.swift
import Foundation
public func callDyn(_ x: AnyObject) -> Int? { x.dynVal?() }
