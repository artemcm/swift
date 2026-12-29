// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// Swift's `copy x`: of a consuming value whose type is copyable and not
// trivial (a struct that holds a closure), an explicit_copy_value; of a
// generic value, an explicit_copy_addr. Both stay in the SIL that runs, and
// each copy gives the value it copied. Expected output from native
// `swiftc -Onone`.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func printDecimal(_ n: Int) {
  if n >= 10 { printDecimal(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

func line(_ n: Int) {
  printDecimal(n)
  _ = putchar(10)
}

struct Op {
  var f: (Int) -> Int
}

func twice(_ o: consuming Op, _ x: Int) -> Int {
  let c = copy o
  return c.f(x) + o.f(x)
}

func duplicate<T>(_ x: borrowing T) -> (T, T) {
  (copy x, copy x)
}

func run() {
  let k = 7
  line(twice(Op(f: { $0 * k }), 3))
  let pair = duplicate(41)
  line(pair.0 + pair.1)
  let ops = duplicate(Op(f: { $0 + k }))
  line(ops.0.f(1) * 10 + ops.1.f(2))
}

run()

// CHECK:      {{^}}42{{$}}
// CHECK-NEXT: {{^}}82{{$}}
// CHECK-NEXT: {{^}}89{{$}}
// CHECK-NOT: {{.}}
