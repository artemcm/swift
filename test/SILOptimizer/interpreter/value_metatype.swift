// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil | %FileCheck %s
// RUN: %FileCheck --check-prefix=SIL %s < %t/run.sil

// type(of:) in generic code is a value_metatype of an address, whose type is
// known once substituted: a struct, an enum, a tuple, a function, and a
// metatype here, each compared with `==` on `Any.Type?`
// (is_same_metatype). A concrete type(of:), as in `run`, is folded to a
// metatype before the program runs, as the SIL checks show. Expected output
// from native `swiftc -Onone`.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func say(_ b: Bool) { _ = putchar(b ? 89 : 78) }

struct P { var x: Int }
enum E { case a, b }

func isP<T>(_ t: T) -> Bool { type(of: t) == P.self }
func sameType<T, U>(_ t: T, _ u: U) -> Bool { type(of: t) == type(of: u) }

func run() {
  let p = P(x: 1)
  say(type(of: p) == P.self)
  say(isP(p))
  say(isP(E.a))
  say(sameType(E.a, E.b))
  say(sameType((1, 2), (3, 4)))
  say(sameType((1, 2), (3, 4.0)))
  say(sameType(1, 2.0))
  say(sameType({ (x: Int) in x }, { (y: Int) in y + 1 }))
  say(sameType({ (x: Int) in x }, { (y: Int8) in y }))
  say(sameType(Int.self, Int.self))
  say(sameType(Int.self, Int8.self))
  say(sameType(Optional(1), Optional<Int>.none))
  _ = putchar(10)
}

run()

// CHECK: {{^}}YYNYYNNYNYNY{{$}}
// CHECK-NOT: {{.}}

// SIL-LABEL: sil hidden [ossa] @$s1M3runyyF :
// SIL-NOT:     value_metatype
// SIL-LABEL: } // end sil function '$s1M3runyyF'
// SIL-LABEL: sil hidden [ossa] @$s1M3isPySbxlF :
// SIL:         value_metatype $@thick T.Type, %0
// SIL-LABEL: sil hidden [ossa] @$s1M8sameTypeySbx_q_tr0_lF :
// SIL:         value_metatype $@thick T.Type, %0
// SIL:         value_metatype $@thick U.Type, %1
