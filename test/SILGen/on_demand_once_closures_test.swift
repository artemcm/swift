// Calls of consumed closures (@callable(once)) inlined on demand.
// OnDemandMandatoryInlining has its own inlining loop. It must delete a
// closure that its inlined call consumes, as MandatoryInlining's
// runOnFunctionRecursively does, or the closure leaks and the ownership
// verifier fails (the loop missed upstream d9745b71fd2 and 1d12f173ff3 until
// it was synced).

// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: cat %t/Helpers.swift %t/Callers.swift > %t/One.swift

// One file: on demand matches legacy.
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M \
// RUN:   -enable-experimental-feature OnceFunctions -sil-verify-all \
// RUN:   %t/One.swift -o %t/one.legacy.sil
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M \
// RUN:   -enable-experimental-feature OnceFunctions -sil-verify-all \
// RUN:   %t/One.swift -o %t/one.ondemand.sil -Xllvm -sil-on-demand-emission
// RUN: diff %t/one.legacy.sil %t/one.ondemand.sil

// The helpers in a secondary file: only on demand inlines them.
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M \
// RUN:   -enable-experimental-feature OnceFunctions -sil-verify-all \
// RUN:   -primary-file %t/Callers.swift %t/Helpers.swift \
// RUN:   -Xllvm -sil-on-demand-emission | %FileCheck %s
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M \
// RUN:   -enable-experimental-feature OnceFunctions -sil-verify-all \
// RUN:   -primary-file %t/Callers.swift %t/Helpers.swift \
// RUN:   | %FileCheck %s --check-prefix=LEGACY

// REQUIRES: swift_feature_OnceFunctions

// LEGACY-LABEL: sil hidden @$s1M12trivialValueySbSi_SitF :
// LEGACY:         function_ref @$s1M3andyS2b_SbyKXKOontKF
// LEGACY:       } // end sil function '$s1M12trivialValueySbSi_SitF'

// CHECK-LABEL: sil hidden @$s1M12trivialValueySbSi_SitF :
// CHECK-NOT:     partial_apply
// CHECK-NOT:     function_ref @$s1M3andyS2b_SbyKXKOontKF
// CHECK:       } // end sil function '$s1M12trivialValueySbSi_SitF'

// CHECK-LABEL: sil hidden @$s1M13copyableValueySbSi_SStF :
// CHECK-NOT:     partial_apply
// CHECK:       } // end sil function '$s1M13copyableValueySbSi_SStF'

// CHECK-LABEL: sil hidden @$s1M13borrowedValueySbSi_SitF :
// CHECK-NOT:     partial_apply
// CHECK:       } // end sil function '$s1M13borrowedValueySbSi_SitF'

// The inlined call consumes the resource; the path that drops the closure
// destroys the resource instead.
// CHECK-LABEL: sil hidden @$s1M13consumedValueySbSi_SitF :
// CHECK-NOT:     partial_apply
// CHECK:         cond_br {{%.*}}, [[CALL:bb[0-9]+]], [[DROP:bb[0-9]+]]
// CHECK:       [[CALL]]:
// CHECK:         apply {{%.*}}([[RESOURCE:%[0-9]+]]) : $@convention(thin) (@owned Resource) -> Bool
// CHECK:       [[DROP]]:
// CHECK:         release_value [[RESOURCE]]
// CHECK:       } // end sil function '$s1M13consumedValueySbSi_SitF'

// A closure that the inlined body never calls is still deleted.
// CHECK-LABEL: sil hidden @$s1M14droppedClosureySbSSF :
// CHECK-NOT:     partial_apply
// CHECK:       } // end sil function '$s1M14droppedClosureySbSSF'

//--- Helpers.swift

struct Resource: ~Copyable {
  let value: Int
  init(_ value: Int) { self.value = value }
  deinit {}
}

@inline(never)
func consume(_ resource: consuming Resource) -> Bool { resource.value > 0 }

@inline(never)
func borrow(_ resource: borrowing Resource) -> Bool { resource.value > 0 }

@_transparent
func and(_ lhs: Bool, _ rhs: @autoclosure @callable(once) () throws -> Bool) rethrows -> Bool {
  lhs ? try rhs() : false
}

@_transparent
func callEscaping(_ f: @escaping @autoclosure @callable(once) () -> Bool) -> Bool {
  f()
}

@_transparent
func drop(_ f: @autoclosure @callable(once) () -> Bool) -> Bool {
  false
}

//--- Callers.swift

func trivialValue(_ a: Int, _ b: Int) -> Bool { and(a > 0, b > 0) }

func copyableValue(_ a: Int, _ s: String) -> Bool { and(a > 0, s.isEmpty) }

func borrowedValue(_ a: Int, _ x: Int) -> Bool {
  let resource = Resource(x)
  return and(a > 0, borrow(resource))
}

func consumedValue(_ a: Int, _ x: Int) -> Bool {
  let resource = Resource(x)
  return and(a > 0, consume(resource))
}

func escapingClosure(_ s: String) -> Bool { callEscaping(s.isEmpty) }

func droppedClosure(_ s: String) -> Bool { drop(s.isEmpty) }
