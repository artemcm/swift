// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/run.out 2> %t/run.err
// RUN: %FileCheck %s --check-prefix=RUN-OUT < %t/run.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/run.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -D TRAP -diagnostic-style llvm > %t/trap.out 2> %t/trap.err
// RUN: %FileCheck %s --check-prefix=TRAP-OUT -DTRAP_STATUS=%trap-status < %t/trap.out
// RUN: %FileCheck %s --check-prefix=TRAP-ERR < %t/trap.err

// swift-frontend -interpret-sil runs a Swift program by interpreting its SIL, that
// is, the module after the mandatory pipeline, before ownership lowering. stdout
// carries only the program's output; the frontend's exit status is the
// program's. This program stays inside what the interpreter covers so far:
// Int32 arithmetic, recursion, calls, and putchar.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func printDecimal(_ n: Int32) {
  if n >= 10 { printDecimal(n / 10) }
  _ = putchar(48 + n % 10)
}

func printLine(_ n: Int32) {
  printDecimal(n)
  _ = putchar(10)
}

func fib(_ n: Int32) -> Int32 {
  n < 2 ? n : fib(n - 1) + fib(n - 2)
}

func triangle(_ n: Int32) -> Int32 {
  n == 0 ? 0 : n + triangle(n - 1)
}

func big() -> Int32 { 2_000_000_000 }
func double(_ x: Int32) -> Int32 { x * 2 }

printLine(fib(20))
printLine(triangle(100))
#if TRAP
printLine(double(big()))
#endif
printLine(42)

// RUN-OUT:      {{^}}6765{{$}}
// RUN-OUT-NEXT: {{^}}5050{{$}}
// RUN-OUT-NEXT: {{^}}42{{$}}
// RUN-OUT-NEXT: {{^}}exit status: 0{{$}}
// RUN-OUT-NOT: {{.}}
// RUN-OUT-NOT:  sil-interpreter
// QUIET-NOT:    {{.}}

// The trap stops the program before 42: the output so far, then status 133.
// TRAP-OUT:      {{^}}6765{{$}}
// TRAP-OUT-NEXT: {{^}}5050{{$}}
// TRAP-OUT-NEXT: {{^}}exit status: [[TRAP_STATUS]]{{$}}
// TRAP-ERR:      interpret_sil.swift:[[@LINE-21]]:{{[0-9]+}}: error: interpreted program trapped: arithmetic overflow
// TRAP-ERR:      interpret_sil.swift:[[@LINE-22]]:{{[0-9]+}}: note: in 'double'
// TRAP-ERR:      interpret_sil.swift:[[@LINE-18]]:{{[0-9]+}}: note: in @main
