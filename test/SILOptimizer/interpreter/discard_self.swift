// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil | %FileCheck %s
// RUN: %FileCheck --check-prefix=SIL %s < %t/run.sil

// `discard self` ends a noncopyable value without running its deinit: it
// lowers to a drop_deinit of the value, which a destroy_value ends, and
// that destroys the fields alone, which run no deinit here (Swift lets a
// type discard itself only when its fields are trivial). A generic type's
// destroy is checked for the type its parameter stands for. Expected
// output from native `swiftc -Onone`; none of the three deinits runs.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Token: ~Copyable {
  var id: Int32
  var weight: Int32

  consuming func cash() -> Int32 {
    let total = id + weight
    discard self
    return total
  }

  deinit { _ = putchar(68) }
}

struct Point { var x: Int32; var y: Int32 }

struct Pin: ~Copyable {
  var at: Point
  var color: UInt8

  consuming func release() -> Point {
    let spot = at
    discard self
    return spot
  }

  deinit { _ = putchar(80) }
}

struct Tagged<T>: ~Copyable {
  var code: Int32

  consuming func take() -> Int32 {
    let c = code
    discard self
    return c
  }

  deinit { _ = putchar(84) }
}

func run() {
  _ = putchar(Token(id: 60, weight: 5).cash())
  let p = Pin(at: Point(x: 73, y: 72), color: 1).release()
  _ = putchar(p.x)
  _ = putchar(p.y)
  _ = putchar(Tagged<Double>(code: 74).take())
  _ = putchar(10)
}

run()

// CHECK: {{^}}AIHJ{{$}}
// CHECK-NOT: {{.}}

// SIL-LABEL: sil hidden [ossa] @$s1M5TokenV4cashs5Int32VyF :
// SIL:         [[DROPPED:%[0-9]+]] = drop_deinit
// SIL-NEXT:    destroy_value [[DROPPED]]
// SIL-LABEL: } // end sil function '$s1M5TokenV4cashs5Int32VyF'
// SIL-LABEL: sil hidden [ossa] @$s1M6TaggedV4takes5Int32VyF :
// SIL:         [[DROPPED:%[0-9]+]] = drop_deinit
// SIL-NEXT:    destroy_value [[DROPPED]]
// SIL-LABEL: } // end sil function '$s1M6TaggedV4takes5Int32VyF'
