// RUN: %empty-directory(%t)
// RUN: split-file --leading-lines %s %t
// RUN: %{python} %S/Inputs/stop_record.py %t/exit.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > %t/exit.out 2>&1
// RUN: %FileCheck %s --check-prefix=EXIT < %t/exit.out
// RUN: %{python} %S/Inputs/stop_record.py %t/trap.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/trap.swift -module-name M > %t/trap.out 2>&1
// RUN: %FileCheck %s --check-prefix=TRAP -DTRAP_STATUS=%trap-status < %t/trap.out
// RUN: %{python} %S/Inputs/stop_record.py %t/abort.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/abort.swift -module-name M > %t/abort.out 2>&1
// RUN: %FileCheck %s --check-prefix=ABORT < %t/abort.out
// RUN: %{python} %S/Inputs/stop_record.py %t/class.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/class.swift -module-name M > %t/class.out 2>&1
// RUN: %FileCheck %s --check-prefix=CLASS < %t/class.out
// RUN: %{python} %S/Inputs/stop_record.py %t/limit.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/limit.swift -module-name M -interpret-sil-max-steps=100 > %t/limit.out 2>&1
// RUN: %FileCheck %s --check-prefix=LIMIT < %t/limit.out

// -interpret-sil-stop-json=<file> writes how the run ended, one JSON object
// on a line. Inputs/stop_record.py runs each case with the option and again
// without it, fails if the option changes the stdout, stderr, or exit
// status, and prints the record field by field, as Python's json reads it,
// after the run's stdout and stderr. The record's location is the one the
// stop's diagnostic shows. The kinds a Swift program reaches: an exit, a
// trap, an abort, and a limitation, at an instruction and at the step limit
// (stop_record.sil has the others, and a message that JSON escapes).

// A path the record cannot be written to is diagnosed, and the frontend
// fails, though the program returned 0.
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/missing/record.json > %t/unwritable.out 2>&1
// RUN: %FileCheck %s --check-prefix=UNWRITABLE < %t/unwritable.out
// UNWRITABLE:      5
// UNWRITABLE-NEXT: error: error opening '{{.*}}record.json' for output: {{.+}}
// UNWRITABLE-NEXT: exit status: 1

// -interpret-sil-max-steps takes a positive Int64.
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/limit.swift -module-name M -interpret-sil-max-steps=9223372036854775807 2>&1 | %FileCheck %s --check-prefix=LARGEST
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=0 2>&1 | %FileCheck %s --check-prefix=ZERO
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=-5 2>&1 | %FileCheck %s --check-prefix=NEGATIVE
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=ten 2>&1 | %FileCheck %s --check-prefix=WORD
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=9223372036854775808 2>&1 | %FileCheck %s --check-prefix=TOO-LARGE
// LARGEST: {{^}}exit status: 0
// ZERO: error: invalid value '0' in '-interpret-sil-max-steps=0'
// NEGATIVE: error: invalid value '-5' in '-interpret-sil-max-steps=-5'
// WORD: error: invalid value 'ten' in '-interpret-sil-max-steps=ten'
// TOO-LARGE: error: invalid value '9223372036854775808' in '-interpret-sil-max-steps=9223372036854775808'

//--- exit.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

_ = putchar(53)
_ = putchar(10)

// EXIT:      5
// EXIT-NEXT: exit status: 0
// EXIT-NEXT: kind: "exit"
// EXIT-NEXT: category: "returned"
// EXIT-NEXT: instruction: null
// EXIT-NEXT: builtin: null
// EXIT-NEXT: function: "main"
// EXIT-NEXT: location: null
// EXIT-NEXT: message: "main returned 0"
// EXIT-NEXT: status: 0
// EXIT-NEXT: steps: {{[1-9][0-9]*}}

//--- trap.swift
func add(_ a: Int8, _ b: Int8) -> Int8 {
  // TRAP: trap.swift:[[LINE:[0-9]+]]:[[COLUMN:[0-9]+]]: error: interpreted program trapped: arithmetic overflow
  a + b
}

_ = add(100, 100)

// TRAP:      exit status: [[TRAP_STATUS]]
// TRAP-NEXT: kind: "trap"
// TRAP-NEXT: category: "program"
// TRAP-NEXT: instruction: "cond_fail"
// TRAP-NEXT: builtin: null
// TRAP-NEXT: function: "$s1M3addys4Int8VAD_ADtF"
// TRAP-NEXT: location: {"file": "trap.swift", "line": [[LINE]], "column": [[COLUMN]]}
// TRAP-NEXT: message: "arithmetic overflow"
// TRAP-NEXT: status: [[TRAP_STATUS]]
// TRAP-NEXT: steps: {{[1-9][0-9]*}}

//--- abort.swift
var counter: Int32 = 0

func bump(_ x: inout Int32) {
  // ABORT: abort.swift:[[LINE:[0-9]+]]:[[COLUMN:[0-9]+]]: error: interpreted program trapped: Simultaneous accesses to #{{[0-9]+}}, but modification requires exclusive access
  counter += 1
  x += 1
}

bump(&counter)

// ABORT:      exit status: 134
// ABORT-NEXT: kind: "abort"
// ABORT-NEXT: category: "program"
// ABORT-NEXT: instruction: "begin_access"
// ABORT-NEXT: builtin: null
// ABORT-NEXT: function: "$s1M4bumpyys5Int32VzF"
// ABORT-NEXT: location: {"file": "abort.swift", "line": [[LINE]], "column": [[COLUMN]]}
// ABORT-NEXT: message: "Simultaneous accesses to #{{[0-9]+}}, but modification requires exclusive access"
// ABORT-NEXT: status: 134
// ABORT-NEXT: steps: {{[1-9][0-9]*}}

//--- class.swift
final class Box {
  var value = 1
}

// CLASS: class.swift:[[LINE:[0-9]+]]:[[COLUMN:[0-9]+]]: error: cannot interpret program: instruction not implemented: `{{.*}}alloc_ref $Box`
let box = Box()

// CLASS:      exit status: 1
// CLASS-NEXT: kind: "limitation"
// CLASS-NEXT: category: "instruction"
// CLASS-NEXT: instruction: "alloc_ref"
// CLASS-NEXT: builtin: null
// CLASS-NEXT: function: "$s1M3BoxCACycfC"
// CLASS-NEXT: location: {"file": "class.swift", "line": [[LINE]], "column": [[COLUMN]]}
// CLASS-NEXT: message: "instruction not implemented: `{{.*}}alloc_ref $Box`"
// CLASS-NEXT: status: null
// CLASS-NEXT: steps: {{[1-9][0-9]*}}

//--- limit.swift
var n = 0
while n < 1000 {
  n += 1
}

// LIMIT: limit.swift:[[LINE:[0-9]+]]:[[COLUMN:[0-9]+]]: error: cannot interpret program: step limit of 100 reached

// LIMIT:      exit status: 1
// LIMIT-NEXT: kind: "limitation"
// LIMIT-NEXT: category: "limit"
// LIMIT-NEXT: instruction: "{{[a-z_]+}}"
// LIMIT-NEXT: builtin: null
// LIMIT-NEXT: function: "main"
// LIMIT-NEXT: location: {"file": "limit.swift", "line": [[LINE]], "column": [[COLUMN]]}
// LIMIT-NEXT: message: "step limit of 100 reached"
// LIMIT-NEXT: status: null
// LIMIT-NEXT: steps: 101
