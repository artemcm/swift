// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err

// A closure value passed where a closure that may not escape is expected
// goes through convert_escape_to_noescape, and its lifetime through
// mark_dependence: both pass the same closure on. The expected lines are
// what the native -Onone program prints.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func out(_ n: Int) {
  if n < 0 { _ = putchar(45); digits(0 - n) } else { digits(n) }
  _ = putchar(10)
}

func digits(_ n: Int) {
  if n >= 10 { digits(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

func sum(upTo n: Int, _ f: (Int) -> Int) -> Int {
  var total = 0
  var i = 1
  while i <= n {
    total += f(i)
    i += 1
  }
  return total
}

func twice(_ x: Int, _ f: (Int) -> Int) -> Int { f(f(x)) }

func triple(_ x: Int) -> Int { 3 * x }

struct Scaler {
  var factor: Int
  var apply: (Int) -> Int
}

// A function reference.
out(sum(upTo: 10, triple))
// A closure stored in a local.
let square: (Int) -> Int = { $0 * $0 }
out(sum(upTo: 4, square))
// A closure with a captured value, stored in a struct.
let offset = -7
let scaler = Scaler(factor: 2, apply: { $0 * 2 + offset })
out(twice(5, scaler.apply))
// A non-escaping parameter passed on to another.
func both(_ x: Int, _ f: (Int) -> Int) -> Int { twice(x, f) + sum(upTo: 2, f) }
out(both(3, triple))

// CHECK:      {{^}}165{{$}}
// CHECK-NEXT: {{^}}30{{$}}
// CHECK-NEXT: {{^}}-1{{$}}
// CHECK-NEXT: {{^}}36{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
