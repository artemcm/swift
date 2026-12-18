// RUN: not %target-swift-frontend -interpret-sil -primary-file %s -module-name M 2>&1 | %FileCheck %s

// The interpreter runs a whole program, so -interpret-sil does not take
// primary files.

// CHECK: error: -interpret-sil runs the whole program and is incompatible with -primary-file

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32
_ = putchar(10)
