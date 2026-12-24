// RUN: not %target-swift-frontend -interpret-sil %s -module-name M 2>&1 | %FileCheck %s
// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/stop_record.py %t/record.json %target-swift-frontend -interpret-sil -interpret-sil-recent=0 %s -module-name M 2>&1 | %FileCheck %s --check-prefix=RECORD
// RECORD:      kind: "limitation"
// RECORD-NEXT: category: "limit"

// A closure that captures a closure makes a chain of values, which the
// compiler releases recursively on its own stack. A chain deeper than the
// interpreter's limit stops the run instead of crashing the compiler.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

var f: () -> Int32 = { 0 }
var i = 0
while i < 20_000 {
  let g = f
  f = { g() + 1 }
  i += 1
}
_ = putchar(65)

// CHECK: error: cannot interpret program: closures nested more than 10000 deep
