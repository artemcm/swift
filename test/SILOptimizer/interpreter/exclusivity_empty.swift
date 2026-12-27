// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// Compiled code checks no access to a type known to be empty, which has no
// memory, so an access to one that overlaps another is not a conflict, and
// the program runs on.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Empty {}

var empty = Empty()
var void: Void = ()

func touch(_ x: inout Empty) {
  empty = Empty()
}

func touchVoid(_ x: inout Void) {
  void = ()
}

touch(&empty)
touchVoid(&void)
_ = putchar(111)
_ = putchar(107)
_ = putchar(10)

// The native program prints the same.
// CHECK: ok
