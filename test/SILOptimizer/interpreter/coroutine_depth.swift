// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/read.out 2> %t/read.err
// RUN: %FileCheck %s --check-prefix=READ < %t/read.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/read.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -D TRAP > %t/trap.out 2> %t/trap.err
// RUN: %FileCheck %s --check-prefix=TRAP-OUT -DTRAP_STATUS=%trap-status < %t/trap.out
// RUN: %FileCheck %s --check-prefix=TRAP-ERR < %t/trap.err

// A recursive accessor nests coroutines as deep as it recurses, and the
// frame of each suspended coroutine holds the token of the next. The
// interpreter frees such a chain without recursing on the compiler's stack
// once per coroutine: when the coroutines finish (READ), and when the
// program traps while they are suspended (TRAP). Either crashed the compiler
// at about 20,000 levels. The output is a native build's.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Tower {
  var base: Int
  subscript(level: Int) -> Int {
    _read {
      if level == 0 { yield base } else { yield self[level - 1] }
    }
    _modify {
      if level == 0 { yield &base } else { yield &self[level - 1] }
    }
  }
}

func readTop() -> Int {
  let tower = Tower(base: 7)
  return tower[50_000]
}

// Overflows inside the access, while 50,000 coroutines are suspended.
func bumpTop() {
  var tower = Tower(base: Int.max)
  tower[50_000] += 1
}

_ = putchar(Int32(48 + readTop()))
_ = putchar(10)
#if TRAP
bumpTop()
#endif

// READ:      {{^}}7{{$}}
// READ-NEXT: {{^}}exit status: 0{{$}}
// READ-NOT:  {{.}}
// QUIET-NOT: {{.}}

// TRAP-OUT:      {{^}}7{{$}}
// TRAP-OUT-NEXT: {{^}}exit status: [[TRAP_STATUS]]{{$}}
// TRAP-ERR: error: interpreted program trapped: arithmetic overflow
