// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: %target-swift-frontend -emit-module -O -module-name A %t/A.swift -o %t/A.swiftmodule
// RUN: %target-swift-frontend -emit-sil -Onone -I %t -module-name main %t/main.swift | %FileCheck %s

// MandatoryPerformanceOptimizations specializes the deserialized callIt for
// the @_noLocks caller. The specialization inherits the deserialized
// function's Canonical stage, ahead of the raw floor, but its body is new:
// devirtualization turned the witness call into a direct call to an
// @inline(always) function, which InlineAlwaysInlining must still inline.

// CHECK-LABEL: sil shared {{.*}}@$s1A6callItySixAA1PRzlF4main1SV_Tg5 :
// CHECK-NOT:     function_ref
// CHECK:         integer_literal ${{.*}}, 42
// CHECK-NOT:     function_ref
// CHECK-LABEL: } // end sil function '$s1A6callItySixAA1PRzlF4main1SV_Tg5'

//--- A.swift
public protocol P { func foo() -> Int }

@inlinable
public func callIt<T: P>(_ t: T) -> Int { return t.foo() }

//--- main.swift
import A

struct S: P {
  @inline(always) func foo() -> Int { return 42 }
}

@_noLocks
func entry() -> Int { return callIt(S()) }
