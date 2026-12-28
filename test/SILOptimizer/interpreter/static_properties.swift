// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err

// A static property with a constant initializer gets a static initializer,
// here an enum (an Optional). Reading the global crashed the compiler: an
// instruction of a static initializer has no function, and the enum's case
// index was asked of its function's module. The property's addressor
// returns the global's address as a raw pointer (address_to_pointer), which
// the caller turns back into an address (pointer_to_address). The expected
// lines are what the native -Onone program prints.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum SG {
  static var x: Int? = 7
}

// CHECK: {{^}}7{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
_ = putchar(Int32(48 + (SG.x ?? 0)))
_ = putchar(10)
