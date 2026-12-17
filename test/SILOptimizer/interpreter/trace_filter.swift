// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=blocks -interpret-sil-trace-function=pick 2> %t/decl.txt
// RUN: %FileCheck %s < %t/decl.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=blocks '-interpret-sil-trace-function=$s1M4pickySiSbF' 2> %t/sil.txt
// RUN: %FileCheck %s < %t/sil.txt

// -interpret-sil-trace-function keeps the chosen level inside the named
// function (by declaration or SIL name) and its callees; elsewhere the trace
// shows calls only.

func leaf(_ x: Int) -> Int { x > 0 ? x : -x }
func pick(_ b: Bool) -> Int { b ? leaf(1) : leaf(-2) }
func other(_ x: Int) -> Int { x > 1 ? 1 : 0 }

_ = other(pick(false))

// CHECK-NOT:  bb
// CHECK:      call 'pick'((0)) [body]
// CHECK-NEXT:   bb0(%0 = (0))
// CHECK-NEXT:   bb2()
// CHECK-NEXT:   call 'leaf'((-2)) [body]
// CHECK-NEXT:     bb0(%0 = (-2))
// CHECK:        return 'leaf' = (2)
// CHECK:      return 'pick' = (2)
// CHECK-NEXT: call 'other'((2)) [body]
// CHECK-NEXT: return 'other' = (1)
// CHECK-NOT:  bb
