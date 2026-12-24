// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=ERR < %t/err

// A static property with a constant initializer gets a static initializer,
// here an enum (an Optional). Reading the global crashed the compiler: an
// instruction of a static initializer has no function, and the enum's case
// index was asked of its function's module. The property's addressor returns
// the global's address as a raw pointer (address_to_pointer), which the
// interpreter does not handle yet, so the run stops there; natively the
// program prints 7.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum SG {
  // ERR: static_properties.swift:[[@LINE+1]]:14: error: cannot interpret program: instruction not implemented: `{{.*}} = address_to_pointer
  static var x: Int? = 7
}

_ = putchar(Int32(48 + (SG.x ?? 0)))
_ = putchar(10)

// CHECK: exit status: 1
