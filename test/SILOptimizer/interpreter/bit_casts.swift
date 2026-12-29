// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil | %FileCheck %s
// RUN: %FileCheck --check-prefix=SIL %s < %t/run.sil

// unsafeBitCast between trivial types is an unchecked_trivial_bit_cast in
// the SIL that runs: between integers, between an integer and a float of
// its width, out of a struct of one field, and from a struct to a tuple of
// its fields. Expected output from native `swiftc -Onone`.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func printDecimal(_ n: UInt64) {
  if n >= 10 { printDecimal(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

func line(_ n: UInt64) {
  printDecimal(n)
  _ = putchar(10)
}

struct W { var x: Int }
struct Pair { var a: Int32; var b: Int32 }

func run() {
  line(unsafeBitCast(Int64(-2), to: UInt64.self))
  let d = unsafeBitCast(1.5, to: UInt64.self)
  line(d)
  line(unsafeBitCast(d, to: Double.self) == 1.5 ? 1 : 0)
  line(UInt64(unsafeBitCast(Float(-0.5), to: UInt32.self)))
  line(UInt64(unsafeBitCast(W(x: 77), to: Int.self)))
  let t = unsafeBitCast(Pair(a: 1, b: 2), to: (Int32, Int32).self)
  line(UInt64(t.0) * 10 + UInt64(t.1))
}

run()

// CHECK:      {{^}}18446744073709551614{{$}}
// CHECK-NEXT: {{^}}4609434218613702656{{$}}
// CHECK-NEXT: {{^}}1{{$}}
// CHECK-NEXT: {{^}}3204448256{{$}}
// CHECK-NEXT: {{^}}77{{$}}
// CHECK-NEXT: {{^}}12{{$}}
// CHECK-NOT: {{.}}

// SIL-LABEL: sil hidden [ossa] @$s1M3runyyF :
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $UInt64
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $UInt64
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $Double
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $UInt32
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $Int
// SIL:         unchecked_trivial_bit_cast {{%[0-9]+}} to $(Int32, Int32)
// SIL-LABEL: } // end sil function '$s1M3runyyF'
