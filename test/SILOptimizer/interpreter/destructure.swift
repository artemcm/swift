// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// The mandatory pipeline takes a struct apart with destructure_struct to
// switch on a stored property of a non-trivial struct (here it holds a
// closure), and a tuple with destructure_tuple to bind a tuple pattern. The
// expected lines are what the native -Onone program prints.

// SIL-LABEL: sil hidden [ossa] @$s1M3runySiSbF :
// SIL: destructure_struct
// SIL: destructure_tuple
// SIL: } // end sil function '$s1M3runySiSbF'

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func digits(_ n: Int) {
  if n >= 10 { digits(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

enum E {
  case a(() -> Int)
  case b(Int)
}

struct S {
  var e: E
  var n: Int
}

struct Box<T> {
  var value: T
}

func pair(_ k: Int) -> (() -> Int, Int) {
  return ({ k * 2 }, k + 1)
}

func run(_ flag: Bool) -> Int {
  var v = flag ? S(e: .a({ 40 }), n: 1) : S(e: .b(5), n: 2)
  var total = 0
  switch v.e {
  case .a(let f): total += f()
  case .b(let x): total += x
  }
  v.n += 1
  let (g, m) = pair(3)
  total += g() + m
  var bx: Box<S> = Box(value: v)
  switch bx.value.e {
  case .a(let f): total += f() * 100
  case .b(let x): total += x * 100
  }
  bx.value.n += 1
  return total + bx.value.n
}

// CHECK: {{^}}4053{{$}}
// CHECK-NEXT: {{^}}519{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
digits(run(true))
_ = putchar(10)
digits(run(false))
_ = putchar(10)
