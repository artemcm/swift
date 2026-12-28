// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/run.out 2> %t/run.err
// RUN: %FileCheck %s < %t/run.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/run.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -D BOX -diagnostic-style llvm > %t/box.out 2> %t/box.err
// RUN: %FileCheck %s --check-prefix=BOX-OUT < %t/box.out
// RUN: %FileCheck %s --check-prefix=BOX-ERR < %t/box.err

// The constructs of the L1 corpus (Interpreter/corpus/L1 in the project):
// closures with captured context, typed throws through generic functions,
// enums with payloads, generic code that queries type layout, and Double,
// all interpreted from the real standard-library bodies.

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

// partial_apply: a returned closure capturing a let, and composition.
func makeAdder(_ k: Int) -> (Int) -> Int { { $0 + k } }
func compose(_ f: @escaping (Int) -> Int, _ g: @escaping (Int) -> Int) -> (Int) -> Int { { g(f($0)) } }
let add7 = makeAdder(7)
out(compose(add7, { $0 * 3 })(1))

// try_apply and throw, through a generic function over the error type.
enum Failure: Error { case odd(Int) }
func half(_ n: Int) throws(Failure) -> Int {
  if n % 2 != 0 { throw .odd(n) }
  return n / 2
}
func twice<E: Error>(_ f: () throws(E) -> Int) throws(E) -> Int { try f() + f() }
out((try? twice { () throws(Failure) -> Int in try half(10) }) ?? -1)
do {
  _ = try half(9)
} catch {
  switch error { case .odd(let n): out(n) }
}

// select_enum, getEnumTag and sizeof through generic standard-library code.
enum Shape { case square(Int), rect(Int, Int), none }
func area(_ s: Shape) -> Int {
  switch s {
  case .square(let a): return a * a
  case .rect(let w, let h): return w * h
  case .none: return 0
  }
}
out(area(.square(4)) + area(.rect(2, 3)) + area(.none))
out(abs(-12))
out(Int((abs(-2.25) * 1000).rounded()))

// Double arithmetic and conversions.
var x = 1.0
for _ in 0..<10 { x = x / 2 + 1 }
out(Int(x * 1_000_000))
out(Int(Double(Int32.max) / 1000))
out((0.1 + 0.2) == 0.3 ? 1 : 0)

#if BOX
// A local var captured by an escaping closure lives in a box, which is L2.
func counter() -> () -> Int {
  var n = 0
  return { n += 1; return n }
}
out(counter()())
#endif

// CHECK:      {{^}}24{{$}}
// CHECK-NEXT: {{^}}10{{$}}
// CHECK-NEXT: {{^}}9{{$}}
// CHECK-NEXT: {{^}}22{{$}}
// CHECK-NEXT: {{^}}12{{$}}
// CHECK-NEXT: {{^}}2250{{$}}
// CHECK-NEXT: {{^}}1999023{{$}}
// CHECK-NEXT: {{^}}2147483{{$}}
// CHECK-NEXT: {{^}}0{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT:  {{.}}

// BOX-OUT:      {{^}}2147483{{$}}
// BOX-OUT-NEXT: {{^}}0{{$}}
// BOX-OUT-NEXT: {{^}}exit status: 1{{$}}
// BOX-ERR:      error: cannot interpret program: instruction not implemented: `{{.*}}alloc_box
