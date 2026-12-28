// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/run.out 2> %t/run.err
// RUN: %FileCheck %s < %t/run.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/run.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -D DIVIDE -diagnostic-style llvm > %t/divide.out 2> %t/divide.err
// RUN: %FileCheck %s --check-prefix=DIVIDE-OUT -DTRAP_STATUS=%trap-status < %t/divide.out
// RUN: %FileCheck %s --check-prefix=DIVIDE-ERR < %t/divide.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -D LIMIT -diagnostic-style llvm > %t/limit.out 2> %t/limit.err
// RUN: %FileCheck %s --check-prefix=LIMIT-OUT < %t/limit.out
// RUN: %FileCheck %s --check-prefix=LIMIT-ERR < %t/limit.err

// The constructs the L0 corpus needs (Interpreter/corpus/L0 in the project),
// interpreted from the real standard-library bodies: global variables, stack
// memory, for-in over Range and ClosedRange (witness dispatch and the
// IndexingIterator's read coroutine), stride, Optional, and the standard
// library's own fatal errors.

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

var counter = 0
let base = 40 + 2
func bump(_ by: Int) -> Int {
  counter += by
  return counter
}

out(base)
out(bump(3))
out(bump(4))

var squares = 0
for k in 0..<5 { squares += k * k }
out(squares)

var odd = 0
for k in 1...10 {
  if k % 2 == 0 { continue }
  if k > 7 { break }
  odd += k
}
out(odd)

var digitsOf = 0
for k in stride(from: 10, to: 0, by: -3) { digitsOf = digitsOf * 10 + k }
out(digitsOf)

func firstMultiple(of m: Int, below limit: Int) -> Int? {
  var k = 1
  while k < limit {
    if k % m == 0 { return k }
    k += 1
  }
  return nil
}
out(firstMultiple(of: 7, below: 20) ?? -1)
out(firstMultiple(of: 70, below: 20) ?? -1)
out(max(3, 9) - min(3, 9) + abs(-4))

#if DIVIDE
// A divisor known only at run time, so the mandatory pipeline cannot reject
// the division at compile time.
func divide(_ a: Int, by b: Int) -> Int { a / b }
out(divide(10, by: bump(-7)))
#endif

#if LIMIT
// Classes are level L2, which the interpreter does not cover yet: it stops
// with a limitation, exit status 1.
final class Box { var value = 1 }
out(Box().value)
#endif

// CHECK:      {{^}}42{{$}}
// CHECK-NEXT: {{^}}3{{$}}
// CHECK-NEXT: {{^}}7{{$}}
// CHECK-NEXT: {{^}}30{{$}}
// CHECK-NEXT: {{^}}16{{$}}
// CHECK-NEXT: {{^}}10741{{$}}
// CHECK-NEXT: {{^}}7{{$}}
// CHECK-NEXT: {{^}}-1{{$}}
// CHECK-NEXT: {{^}}10{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT:  {{.}}

// DIVIDE-OUT:      {{^}}-1{{$}}
// DIVIDE-OUT-NEXT: {{^}}10{{$}}
// DIVIDE-OUT-NEXT: {{^}}exit status: [[TRAP_STATUS]]{{$}}
// DIVIDE-ERR:      error: interpreted program trapped: Fatal error: Division by zero
// DIVIDE-ERR:      note: in 'divide'
// DIVIDE-ERR:      l0_programs.swift:[[@LINE-28]]:{{[0-9]+}}: note: in @main

// LIMIT-OUT:      {{^}}-1{{$}}
// LIMIT-OUT-NEXT: {{^}}10{{$}}
// LIMIT-OUT-NEXT: {{^}}exit status: 1{{$}}
// LIMIT-ERR:      error: cannot interpret program: instruction not implemented: `{{.*}}alloc_ref
