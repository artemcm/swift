// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// Optional chaining through a variable binds the Optional at its address,
// and SILGen tests whether it holds a value with select_enum_addr. The
// expected lines are what the native -Onone program prints.

// SIL-LABEL: sil hidden [ossa] @$s1M3runyS2iSgF :
// SIL: select_enum_addr
// SIL: } // end sil function '$s1M3runyS2iSgF'

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func digits(_ n: Int) {
  if n >= 10 { digits(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

struct Counter {
  var n: Int
  mutating func bump(by k: Int) { n += k }
}

func run(_ start: Int?) -> Int {
  var c: Counter? = start.map { Counter(n: $0) }
  c?.n += 10
  c?.bump(by: 5)
  return c?.n ?? 0
}

// CHECK: {{^}}18{{$}}
// CHECK-NEXT: {{^}}0{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
digits(run(3))
_ = putchar(10)
digits(run(nil))
_ = putchar(10)
