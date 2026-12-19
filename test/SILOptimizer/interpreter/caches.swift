// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// The interpreter remembers what a `witness_method` found and the
// substitutions of a call through a witness, per instruction and concrete
// conformance. One call site in a generic function, run for different types,
// still reaches each type's witness.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

protocol Shape {
  func corners() -> Int32
}

struct Triangle: Shape { func corners() -> Int32 { 3 } }
struct Square: Shape { func corners() -> Int32 { 4 } }
struct Wrapped<T: Shape>: Shape {
  var inner: T
  func corners() -> Int32 { inner.corners() + 1 }
}

func corners<T: Shape>(_ shape: T) -> Int32 {
  shape.corners()
}

for _ in 0..<2 {
  _ = putchar(48 + corners(Triangle()))
  _ = putchar(48 + corners(Square()))
  _ = putchar(48 + corners(Wrapped(inner: Triangle())))
  _ = putchar(48 + corners(Wrapped(inner: Square())))
}
_ = putchar(10)

// CHECK: 34453445
