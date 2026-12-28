// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// `!=` of a noncopyable Equatable type takes its operands by address, and
// the mandatory pipeline inlines it, leaving a store_borrow of each
// borrowed operand into a stack allocation. The expected lines are what the
// native -Onone program prints.

// SIL-LABEL: sil hidden [ossa] @$s1M3runyyF :
// SIL: store_borrow
// SIL: } // end sil function '$s1M3runyyF'

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum E: ~Copyable, Equatable {
  case a(Int8, UInt64)
  case b(UInt32)

  static func == (lhs: borrowing E, rhs: borrowing E) -> Bool {
    switch lhs {
    case .a(let x0, let x1):
      switch rhs {
      case .a(let y0, let y1): return x0 == y0 && x1 == y1
      default: return false
      }
    case .b(let x0):
      switch rhs {
      case .b(let y0): return x0 == y0
      default: return false
      }
    }
  }
}

func run() {
  let x = E.a(1, 2)
  var y = E.a(1, 2)
  _ = putchar(x != y ? 89 : 78)
  y = E.b(3)
  _ = putchar(x != y ? 89 : 78)
  _ = putchar(10)
}

// CHECK: {{^}}NY{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
run()
