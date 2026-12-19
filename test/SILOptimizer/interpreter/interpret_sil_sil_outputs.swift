// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/output.sil | %FileCheck %s --check-prefix=OUT
// RUN: %FileCheck %s --check-prefix=SIL < %t/output.sil
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -Xllvm -save-sil=%t/saved.sil | %FileCheck %s --check-prefix=OUT
// RUN: %FileCheck %s --check-prefix=SIL < %t/saved.sil

// -interpret-sil writes the extra SIL outputs it is asked for, -sil-output-path
// and -save-sil, before it runs the program: the SIL that runs, canonical
// OSSA before ownership lowering.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func greet() {
  _ = putchar(72)
  _ = putchar(10)
}
greet()

// OUT: H
// SIL: sil hidden [ossa] @$s1M5greetyyF : $@convention(thin) () -> () {
