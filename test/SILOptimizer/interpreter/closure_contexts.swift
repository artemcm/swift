// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err

// An escaping closure's context owns what it captures. For an address,
// `partial_apply` takes the value into the context and leaves the memory
// to the caller, which deallocates it, so a closure over a generic value
// still gives the value after the memory it was made from is gone, as
// natively (value_deinit_owners.sil has the on-stack closures).

@_silgen_name("putchar") func putchar(_: Int32) -> Int32

func makeClosure<T>(_ x: T) -> () -> T { return { x } }

let f = makeClosure(Int32(5))
_ = putchar(f() + 48)
_ = putchar(f() + 49)
_ = putchar(10)

// CHECK:      {{^}}56{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
