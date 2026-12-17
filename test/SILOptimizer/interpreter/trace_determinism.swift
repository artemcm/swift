// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=memory 2> %t/first.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=memory 2> %t/second.txt
// RUN: diff %t/first.txt %t/second.txt
// RUN: %FileCheck %s '--implicit-check-not={{0x[0-9a-fA-F]{6,}}}' < %t/first.txt

// The same program gives the same trace on every run: memory blocks are
// numbered in allocation order, and no host address is printed.

struct Pair { var a: Int; var b: Int }

func swapped(_ p: Pair) -> Pair {
  var q = p
  let t = q.a
  q.a = q.b
  q.b = t
  return q
}

var total = 0
for i in 0..<2 {
  total += swapped(Pair(a: i, b: i + 1)).a
}

// CHECK: call 'swapped'(((0), (1))) [body]
// CHECK: alloc #{{[0-9]+}} stack
// CHECK: write #{{[0-9]+}} = ((0), (1))
// CHECK: return 'swapped' = ((1), (0))
// CHECK: call 'swapped'(((1), (2))) [body]
