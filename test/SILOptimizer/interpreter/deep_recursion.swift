// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// Recursion that compiled code finishes on a default stack finishes in the
// interpreter too: its frames live on the engine's own stack.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func sum(_ n: Int) -> Int { n == 0 ? 0 : n + sum(n - 1) }

func show(_ n: Int) {
  if n >= 10 { show(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

// Native code at -Onone finishes this (100000 * 100001 / 2) and overflows its
// stack at about twice the depth.
show(sum(100_000))
_ = putchar(10)

// CHECK: 5000050000
