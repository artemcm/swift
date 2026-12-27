// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M 2> %t/default.txt
// RUN: %FileCheck %s --check-prefix=ERROR < %t/default.txt
// RUN: %FileCheck %s --check-prefix=ORDER < %t/default.txt
// RUN: %FileCheck %s --strict-whitespace < %t/default.txt
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-recent=3 2> %t/three.txt
// RUN: %FileCheck %s --check-prefix=THREE --strict-whitespace < %t/three.txt
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-recent=100000 2> %t/most.txt
// RUN: %FileCheck %s --check-prefix=ERROR < %t/most.txt
// RUN: not %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-recent=100001 2>&1 | %FileCheck %s --check-prefix=TOO-MANY
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-recent=0 2> %t/none.txt
// RUN: %FileCheck %s --check-prefix=NONE < %t/none.txt
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=calls 2> %t/traced.txt
// RUN: %FileCheck %s --check-prefix=NONE < %t/traced.txt

// After a stop, the interpreter reports the last calls and block entries, so
// a trap shows how the run got there without a second run. A trace of calls
// already shows it, so the report is left out then. The report is written to
// stderr directly, after the diagnostics are flushed: the default diagnostic
// style holds them back to print them with source snippets.

func divide(_ a: Int, _ b: Int) -> Int { a / b }
func run(_ d: Int) -> Int { divide(10, d) + 1 }
_ = run(0)

// ERROR: error: interpreted program trapped: Fatal error: Division by zero

// ORDER: error: interpreted program trapped: Fatal error: Division by zero
// ORDER: recent interpreter events, oldest first:

// Steps are padded to seven columns, then two spaces per call depth.
// CHECK:      {{^}}recent interpreter events, oldest first:
// CHECK-NEXT: {{^#0     bb0 in @main$}}
// CHECK-NEXT: {{^#1     call 'run' \[body\]$}}
// CHECK-NEXT: {{^#1       bb0 in 'run'$}}
// CHECK-NEXT: {{^#2       call 'divide' \[body\]$}}
// CHECK-NEXT: {{^#2         bb0 in 'divide'$}}

// THREE:      recent interpreter events, oldest first:
// THREE-NEXT: {{^#2         bb0 in 'divide'$}}
// THREE-NEXT: {{^#3         bb1 in 'divide'$}}
// THREE-NEXT: {{^#4         call @\$ss17_assertionFailure.* \[shim\]$}}
// THREE-NOT:  {{^#}}

// NONE-NOT: recent interpreter events

// The events are kept as the program runs, so their count is limited.
// TOO-MANY: error: invalid value '100001' in '-interpret-sil-recent=100001'
