// RUN: %target-swift-frontend -interpret-sil -parse-stdlib %s -module-name M | %FileCheck %s

// Builtin.getEnumTag returns the runtime tag, as compiled code does: the
// cases with a payload are numbered first, then those without one. So
// Optional's `some` is 0 and `none` is 1, though `none` is declared first,
// and the standard library's key paths rely on that.

import Swift

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum E {
  case a
  case b(Int)
  case c
  case d(Int8)
}

func tag<T>(_ value: T) -> Int32 {
  Int32(Builtin.getEnumTag(value))
}

func show(_ n: Int32) {
  _ = putchar(48 + n)
}

show(tag(Optional<Int>.some(5)))
show(tag(Optional<Int>.none))
show(tag(E.a))
show(tag(E.b(1)))
show(tag(E.c))
show(tag(E.d(2)))
_ = putchar(10)

// The native program prints the same.
// CHECK: 012031
