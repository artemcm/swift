// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// MemoryLayout in generic code asks IRGen's layout of the type lowered
// maximally abstracted, as compiled code does: a metatype through a type
// parameter is thick (a pointer), not thin (empty).

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func size<T>(_: T.Type) -> Int { MemoryLayout<T>.size }
func stride<T>(_: T.Type) -> Int { MemoryLayout<T>.stride }
func alignment<T>(_: T.Type) -> Int { MemoryLayout<T>.alignment }

func show(_ n: Int) {
  if n >= 10 { show(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

func line(_ a: Int, _ b: Int, _ c: Int) {
  show(a)
  _ = putchar(32)
  show(b)
  _ = putchar(32)
  show(c)
  _ = putchar(10)
}

line(size(Int.Type.self), stride(Int.Type.self), alignment(Int.Type.self))
line(size(Optional<Int>.self), stride(Optional<Int>.self), size(Int8.self))
line(size((Int8, Int32).self), stride((Int8, Int32).self), alignment((Int8, Int32).self))

// The native program prints the same.
// CHECK:      8 8 8
// CHECK-NEXT: 9 16 1
// CHECK-NEXT: 8 8 4
