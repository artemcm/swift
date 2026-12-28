// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// The standard library's byteSwapped, nonzeroBitCount, leadingZeroBitCount,
// and trailingZeroBitCount, at 8, 16, 32, and 64 bits, which reach the
// int_bswap, int_ctpop, int_ctlz, and int_cttz builtins. Each line is a
// width, a value, its three counts, and from 16 bits on its bytes swapped
// (UInt8's byteSwapped is the value itself), in hex. The expected lines are
// what the native -Onone program prints.

// SIL-DAG: builtin "int_bswap_Int16"
// SIL-DAG: builtin "int_bswap_Int32"
// SIL-DAG: builtin "int_bswap_Int64"
// SIL-DAG: builtin "int_ctpop_Int8"
// SIL-DAG: builtin "int_ctlz_Int8"
// SIL-DAG: builtin "int_cttz_Int8"
// SIL-DAG: builtin "int_ctpop_Int64"
// SIL-DAG: builtin "int_ctlz_Int64"
// SIL-DAG: builtin "int_cttz_Int64"

// CHECK: {{^}}08 00 00 08 08 00 {{$}}
// CHECK-NEXT: {{^}}08 96 04 00 01 96 {{$}}
// CHECK-NEXT: {{^}}08 ff 08 00 00 {{$}}
// CHECK-NEXT: {{^}}08 10 01 03 04 {{$}}
// CHECK-NEXT: {{^}}10 0000 00 10 10 0000 {{$}}
// CHECK-NEXT: {{^}}10 0180 02 07 07 8001 {{$}}
// CHECK-NEXT: {{^}}10 ffff 10 00 00 ffff {{$}}
// CHECK-NEXT: {{^}}20 80000000 01 00 1f 00000080 {{$}}
// CHECK-NEXT: {{^}}20 fffffffe 1f 00 01 feffffff {{$}}
// CHECK-NEXT: {{^}}20 00c0ffee 10 08 01 eeffc000 {{$}}
// CHECK-NEXT: {{^}}40 0000000000000000 00 40 40 0000000000000000 {{$}}
// CHECK-NEXT: {{^}}40 0123456789abcdef 20 07 00 efcdab8967452301 {{$}}
// CHECK-NEXT: {{^}}40 ffffffffffffffff 40 00 00 ffffffffffffffff {{$}}
// CHECK-NEXT: {{^}}40 8000000000000000 01 00 3f 0000000000000080 {{$}}
// CHECK-NEXT: {{^}}40 ffffffffffffffff 40 00 00 ffffffffffffffff {{$}}
// CHECK-NEXT: {{^}}40 0000010000000000 01 17 28 0000000000010000 {{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func out(_ c: Int) { _ = putchar(Int32(c)) }

// The low `nibbles` nibbles of `v` in hex, then a space.
func hex(_ v: UInt64, _ nibbles: Int) {
  var i = nibbles
  while i > 0 {
    i -= 1
    let d = Int((v >> UInt64(4 * i)) & 15)
    out(d < 10 ? 48 + d : 87 + d)
  }
  out(32)
}

// The value, its bit counts, and (from 16 bits on) its bytes swapped.
func counts(_ bits: UInt64, _ width: Int, _ pop: Int, _ lz: Int, _ tz: Int) {
  hex(UInt64(width), 2)
  hex(bits, width / 4)
  hex(UInt64(pop), 2)
  hex(UInt64(lz), 2)
  hex(UInt64(tz), 2)
}

func show(_ v: UInt8) {
  counts(UInt64(v), 8, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  hex(UInt64(v.byteSwapped), 2)
  out(10)
}

func show(_ v: Int8) {
  counts(UInt64(UInt8(bitPattern: v)), 8, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  out(10)
}

func show(_ v: UInt16) {
  counts(UInt64(v), 16, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  hex(UInt64(v.byteSwapped), 4)
  out(10)
}

func show(_ v: Int32) {
  counts(UInt64(UInt32(bitPattern: v)), 32, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  hex(UInt64(UInt32(bitPattern: v.byteSwapped)), 8)
  out(10)
}

func show(_ v: UInt64) {
  counts(v, 64, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  hex(v.byteSwapped, 16)
  out(10)
}

func show(_ v: Int) {
  counts(UInt64(bitPattern: Int64(v)), 64, v.nonzeroBitCount, v.leadingZeroBitCount, v.trailingZeroBitCount)
  hex(UInt64(bitPattern: Int64(v.byteSwapped)), 16)
  out(10)
}

show(0 as UInt8)
show(0x96 as UInt8)
show(-1 as Int8)
show(16 as Int8)
show(0 as UInt16)
show(0x0180 as UInt16)
show(0xFFFF as UInt16)
show(Int32.min)
show(-2 as Int32)
show(0x00C0FFEE as Int32)
show(0 as UInt64)
show(0x0123456789ABCDEF as UInt64)
show(UInt64.max)
show(Int.min)
show(-1 as Int)
show(1 << 40 as Int)
