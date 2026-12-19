// RUN: %target-swift-frontend -interpret-sil %s -module-name M -entry-point-function-name start | %FileCheck %s

// The interpreter runs the program's entry point by its SIL name, which
// -entry-point-function-name sets (and which is `__main_argc_argv` on
// WebAssembly).

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

_ = putchar(79)
_ = putchar(75)
_ = putchar(10)

// CHECK: OK
