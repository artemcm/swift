// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/main.swift %t/other.swift -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// Lazy globals: the globals of a file other than main.swift, one
// initialized from the other, and a static property whose initializer is a
// call. Each addressor runs its initializer through builtin "once" on the
// first access only, so each initializer's letter is printed once. The
// expected lines are what the native -Onone program prints.

// SIL-COUNT-3: builtin "once"

// CHECK: {{^}}[A11 1 16 B200 201]{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}

//--- other.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

// Prints its letter when it runs, and gives the letter's number.
func announce(_ letter: Int32) -> Int {
  _ = putchar(letter)
  return Int(letter) - 64
}

let base = announce(65)
var derived = base + 10

//--- main.swift
func digits(_ n: Int) {
  if n >= 10 { digits(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

enum Box {
  static var count = announce(66) * 100
}

_ = putchar(91)
digits(derived)
_ = putchar(32)
digits(base)
_ = putchar(32)
derived += 5
digits(derived)
_ = putchar(32)
digits(Box.count)
_ = putchar(32)
Box.count += 1
digits(Box.count)
_ = putchar(93)
_ = putchar(10)
