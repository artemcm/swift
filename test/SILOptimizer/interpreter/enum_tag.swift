// RUN: %target-swift-frontend -interpret-sil -parse-stdlib %s -module-name M | %FileCheck %s
// RUN: not %target-swift-frontend -interpret-sil -parse-stdlib %s -module-name M -D OBJC 2>&1 | %FileCheck %s --check-prefix=OBJC
// REQUIRES: objc_interop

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

// IRGen counts a case with an empty, trivial payload, or an unavailable
// case, as one without a payload.
struct Empty {}
enum F {
  case e(())
  case x(Int)
  case y
  case z(Empty)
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
_ = putchar(32)
show(tag(F.e(())))
show(tag(F.x(1)))
show(tag(F.y))
show(tag(F.z(Empty())))
_ = putchar(10)

// A C-compatible enum's tag differs between a generic and a direct
// getEnumTag in compiled code, so the interpreter stops.
#if OBJC
@objc enum C: Int32 { case a = 5, b = 3 }
show(tag(C.a))
#endif
// OBJC: error: cannot interpret program: the runtime tag of case 0 of C is not known

// The native program prints the same.
// CHECK: 012031 1023
