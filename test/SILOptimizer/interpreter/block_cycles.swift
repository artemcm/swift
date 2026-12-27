// RUN: %{python} %S/Inputs/peak_memory.py 32 SMALL LARGE %target-swift-frontend -interpret-sil %s -module-name M -D {} | %FileCheck %s

// A stack allocation is freed when it is deallocated, even if it holds a
// pointer to itself, so the compiler's memory does not grow with the number
// of such allocations a program makes.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Node {
  var next: UnsafeMutablePointer<Node>?
}

func link(_ node: UnsafeMutablePointer<Node>) {
  node.pointee.next = node
}

func run(_ count: Int) -> Int {
  var linked = 0
  var i = 0
  while i < count {
    var node = Node()
    link(&node)
    if node.next != nil {
      linked += 1
    }
    i += 1
  }
  return linked
}

#if LARGE
let count = 200_000
#else
let count = 1_000
#endif
_ = putchar(run(count) == count ? 121 : 110)
_ = putchar(10)

// CHECK: y
// CHECK: y
