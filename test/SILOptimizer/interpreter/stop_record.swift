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

// A run with an earlier run's record at its path removes it first, so a run
// that ends before the pass writes, here at a compile error, leaves none;
// and a run that writes leaves only its own record.
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: test -s %t/reused.json
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/broken.swift -module-name M -interpret-sil-stop-json=%t/reused.json 2>&1 | %FileCheck %s --check-prefix=BROKEN
// RUN: test ! -e %t/reused.json
// BROKEN: error: cannot convert value of type 'String' to specified type 'Int'
// So does a run that ends at an argument refused after the option, or at
// an input that is missing.
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/reused.json -interpret-sil-max-steps=0 2>&1 | %FileCheck %s --check-prefix=ZERO
// RUN: test ! -e %t/reused.json
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/missing.swift -module-name M -interpret-sil-stop-json=%t/reused.json 2>&1 | %FileCheck %s --check-prefix=MISSING
// RUN: test ! -e %t/reused.json
// MISSING: error: {{.*}}missing.swift
// The path cannot name an input, which the record would replace.
// RUN: cp %t/exit.swift %t/input.swift
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/input.swift -module-name M -interpret-sil-stop-json=%t/input.swift 2>&1 | %FileCheck %s --check-prefix=INPUT
// RUN: %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/input.swift -module-name M
// INPUT: error: invalid value '{{.*}}input.swift' in '-interpret-sil-stop-json={{.*}}input.swift'
// Nor a file another argument names, as a file list does, or an input a
// file list names.
// RUN: echo %t/exit.swift > %t/files.txt
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm -filelist %t/files.txt -module-name M -interpret-sil-stop-json=%t/files.txt 2>&1 | %FileCheck %s --check-prefix=FILE-LIST
// RUN: %FileCheck %s --check-prefix=FILE-LIST-KEPT < %t/files.txt
// RUN: cp %t/exit.swift %t/listed.swift
// RUN: echo %t/listed.swift > %t/listed.txt
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm -filelist %t/listed.txt -module-name M -interpret-sil-stop-json=%t/listed.swift 2>&1 | %FileCheck %s --check-prefix=LISTED
// RUN: %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/listed.swift -module-name M
// FILE-LIST: error: invalid value '{{.*}}files.txt' in '-interpret-sil-stop-json={{.*}}files.txt'
// FILE-LIST-KEPT: exit.swift
// LISTED: error: invalid value '{{.*}}listed.swift' in '-interpret-sil-stop-json={{.*}}listed.swift'
// Nor a symbolic link, here to nothing, which leads to a file a write could
// make, such as the SIL output.
// RUN: ln -s %t/linked_output.sil %t/dangling.json
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -sil-output-path %t/linked_output.sil -interpret-sil-stop-json=%t/dangling.json 2>&1 | %FileCheck %s --check-prefix=DANGLING
// RUN: test ! -e %t/linked_output.sil
// DANGLING: error: invalid value '{{.*}}dangling.json' in '-interpret-sil-stop-json={{.*}}dangling.json'
// Nor anything else there before the run that is not a record, whichever
// argument leads to it, if any: a file the path names by mistake, which
// stays; the file a VFS overlay maps an input onto; a header a joined -Xcc
// value names; a symbolic link to an earlier record; or a directory.
// RUN: echo 'notes, not a record' > %t/notes.txt
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/notes.txt 2>&1 | %FileCheck %s --check-prefix=NOTES-REFUSED
// RUN: %FileCheck %s --check-prefix=NOTES < %t/notes.txt
// NOTES-REFUSED: error: invalid value '{{.*}}notes.txt' in '-interpret-sil-stop-json={{.*}}notes.txt'
// NOTES: notes, not a record
// A file that only starts as a record does is no record either: a file list
// or a response file whose first name does, or another tool's JSON whose
// first field is a kind. An earlier record is a whole record.
// RUN: echo '{"kind": "x"}' > %t/kind_list.txt
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm -filelist %t/kind_list.txt -module-name M -interpret-sil-stop-json=%t/kind_list.txt 2>&1 | %FileCheck %s --check-prefix=KIND-LIST
// RUN: %FileCheck %s --check-prefix=KIND-KEPT < %t/kind_list.txt
// RUN: echo '{"kind": "x"} -module-name M' > %t/kind.rsp
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm @%t/kind.rsp %t/exit.swift -interpret-sil-stop-json=%t/kind.rsp 2>&1 | %FileCheck %s --check-prefix=KIND-RSP
// RUN: %FileCheck %s --check-prefix=KIND-KEPT < %t/kind.rsp
// RUN: echo '{"kind": "Pod", "apiVersion": "v1"}' > %t/kind.json
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/kind.json 2>&1 | %FileCheck %s --check-prefix=KIND-JSON
// RUN: %FileCheck %s --check-prefix=KIND-JSON-KEPT < %t/kind.json
// KIND-LIST: error: invalid value '{{.*}}kind_list.txt' in '-interpret-sil-stop-json={{.*}}kind_list.txt'
// KIND-RSP: error: invalid value '{{.*}}kind.rsp' in '-interpret-sil-stop-json={{.*}}kind.rsp'
// KIND-KEPT: {{^}}{"kind": "x"}
// KIND-JSON: error: invalid value '{{.*}}kind.json' in '-interpret-sil-stop-json={{.*}}kind.json'
// KIND-JSON-KEPT: {{^}}{"kind": "Pod", "apiVersion": "v1"}{{$}}
// RUN: cp %t/exit.swift %t/real_main.swift
// RUN: sed -e 's|VIRTUAL|%/t/virtual_main.swift|' -e 's|REAL|%/t/real_main.swift|' %t/overlay.template > %t/overlay.yaml
// RUN: %target-swift-frontend -interpret-sil -diagnostic-style llvm -vfsoverlay %t/overlay.yaml %t/virtual_main.swift -module-name M | %FileCheck %s --check-prefix=OVERLAY-RUNS
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm -vfsoverlay %t/overlay.yaml %t/virtual_main.swift -module-name M -interpret-sil-stop-json=%t/real_main.swift 2>&1 | %FileCheck %s --check-prefix=OVERLAY
// RUN: cmp %t/exit.swift %t/real_main.swift
// OVERLAY-RUNS: 5
// OVERLAY: error: invalid value '{{.*}}real_main.swift' in '-interpret-sil-stop-json={{.*}}real_main.swift'
// RUN: echo '#define STOP_RECORD_HEADER 1' > %t/header.h
// RUN: cp %t/header.h %t/header-copy.h
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -Xcc -include%t/header.h -interpret-sil-stop-json=%t/header.h 2>&1 | %FileCheck %s --check-prefix=HEADER
// RUN: cmp %t/header.h %t/header-copy.h
// HEADER: error: invalid value '{{.*}}header.h' in '-interpret-sil-stop-json={{.*}}header.h'
// RUN: %{python} %S/Inputs/stop_record.py %t/linked_record.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: cp %t/linked_record.json %t/linked_record-copy.json
// RUN: ln -s %t/linked_record.json %t/link.json
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/link.json 2>&1 | %FileCheck %s --check-prefix=LINK
// RUN: test -L %t/link.json
// RUN: cmp %t/linked_record.json %t/linked_record-copy.json
// LINK: error: invalid value '{{.*}}link.json' in '-interpret-sil-stop-json={{.*}}link.json'
// RUN: mkdir %t/directory.json
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/directory.json 2>&1 | %FileCheck %s --check-prefix=DIRECTORY
// DIRECTORY: error: invalid value '{{.*}}directory.json' in '-interpret-sil-stop-json={{.*}}directory.json'
// A file that comes to the path while the run goes on stays too: here the
// SIL -save-sil writes before the program runs. The record is written by
// exclusive create, so its write fails, as at a path it cannot write.
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -Xllvm -save-sil=%t/saved.sil -interpret-sil-stop-json=%t/saved.sil > %t/saved.out 2>&1
// RUN: %FileCheck %s --check-prefix=SAVED < %t/saved.out
// RUN: %FileCheck %s --check-prefix=SAVED-SIL < %t/saved.sil
// SAVED:      5
// SAVED-NEXT: error: error opening '{{.*}}saved.sil' for output: {{.+}}
// SAVED-NEXT: {{^}}exit status: 1{{$}}
// SAVED-SIL: sil_stage canonical
// The value of an option that names no file, such as -module-name's, may
// be the record's path, and the record replaces an earlier one there.
// RUN: cd %t && %{python} %S/Inputs/stop_record.py %t/rec %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name rec > %t/rec.out 2>&1
// RUN: cd %t && %{python} %S/Inputs/stop_record.py %t/rec %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name rec >> %t/rec.out 2>&1
// RUN: %FileCheck %s --check-prefix=NOT-A-FILE < %t/rec.out
// NOT-A-FILE: {{^}}exit status: 0{{$}}
// NOT-A-FILE-NOT: {{.}}
// NOT-A-FILE-NEXT: kind: "exit"
// NOT-A-FILE: {{^}}exit status: 0{{$}}
// NOT-A-FILE-NOT: {{.}}
// NOT-A-FILE-NEXT: kind: "exit"
// A run that ends at an argument refused before the SIL options are read
// removes an earlier record too: one the frontend does not know, and one
// -interpret-sil does not allow.
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/reused.json -no-such-option 2>&1 | %FileCheck %s --check-prefix=UNKNOWN
// RUN: test ! -e %t/reused.json
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/reused.json -enable-deterministic-check 2>&1 | %FileCheck %s --check-prefix=NOT-ALLOWED
// RUN: test ! -e %t/reused.json
// UNKNOWN: error: unknown argument: '-no-such-option'
// NOT-ALLOWED: error: argument '-enable-deterministic-check' is not allowed with '-interpret-sil'
// The record is -interpret-sil's: another action refuses the option, and
// leaves the file at the path.
// RUN: %{python} %S/Inputs/stop_record.py %t/reused.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M > /dev/null 2>&1
// RUN: not %target-swift-frontend -typecheck -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/reused.json 2>&1 | %FileCheck %s --check-prefix=ACTION
// RUN: test -s %t/reused.json
// ACTION: error: option '-interpret-sil-stop-json={{.*}}reused.json' is missing a required argument (-interpret-sil)
// An earlier record is replaced whole, though it is longer than this run's.
// RUN: echo '{"kind": "exit", "category": "returned", "instruction": null, "builtin": null, "function": null, "location": null, "message": "an earlier record, longer than the record this run writes, which a write that did not truncate the file would leave behind it", "status": 0, "steps": 1}' > %t/stale.json
// RUN: %{python} %S/Inputs/stop_record.py %t/stale.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M 2>&1 | %FileCheck %s --check-prefix=EXIT
// The record is written, and the program's output once, when the compiler's
// stdin is closed, so that the record's file takes descriptor 0.
// RUN: %{python} %S/Inputs/stop_record.py --close-stdin %t/no_stdin.json %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M 2>&1 | %FileCheck %s --check-prefix=EXIT

// A path the record cannot be written to is diagnosed, and the frontend
// fails, though the program returned 0.
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -module-name M -interpret-sil-stop-json=%t/missing/record.json > %t/unwritable.out 2>&1
// RUN: %FileCheck %s --check-prefix=UNWRITABLE < %t/unwritable.out
// UNWRITABLE:      5
// UNWRITABLE-NEXT: error: error opening '{{.*}}record.json' for output: {{.+}}
// UNWRITABLE-NEXT: {{^}}exit status: 1{{$}}

// The record goes to a file: not to stdout, "-", which the program's
// output takes, and not to an empty path.
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-stop-json=- 2>&1 | %FileCheck %s --check-prefix=STDOUT
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-stop-json= 2>&1 | %FileCheck %s --check-prefix=NO-PATH
// STDOUT: error: invalid value '-' in '-interpret-sil-stop-json=-'
// NO-PATH: error: invalid value '' in '-interpret-sil-stop-json='

// Refusing "-" ends the SIL options' parsing, as other refused arguments do,
// so a later one is not diagnosed, and "-" is refused once; after an
// argument an earlier parser refuses, "-" is not diagnosed at all.
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-stop-json=- -interpret-sil-max-steps=0 2>&1 | %FileCheck %s --check-prefix=STDOUT-FIRST --implicit-check-not=error:
// STDOUT-FIRST: error: invalid value '-' in '-interpret-sil-stop-json=-'
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -no-such-option -interpret-sil-stop-json=- 2>&1 | %FileCheck %s --check-prefix=STDOUT-LATER --implicit-check-not=error:
// STDOUT-LATER: error: unknown argument: '-no-such-option'

// -interpret-sil-max-steps takes a positive Int64.
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/limit.swift -module-name M -interpret-sil-max-steps=9223372036854775807 2>&1 | %FileCheck %s --check-prefix=LARGEST
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=0 2>&1 | %FileCheck %s --check-prefix=ZERO
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=-5 2>&1 | %FileCheck %s --check-prefix=NEGATIVE
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=ten 2>&1 | %FileCheck %s --check-prefix=WORD
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps=9223372036854775808 2>&1 | %FileCheck %s --check-prefix=TOO-LARGE
// RUN: not %target-swift-frontend -interpret-sil -diagnostic-style llvm %t/exit.swift -interpret-sil-max-steps= 2>&1 | %FileCheck %s --check-prefix=NO-STEPS
// LARGEST: {{^}}exit status: 0
// ZERO: error: invalid value '0' in '-interpret-sil-max-steps=0'
// NEGATIVE: error: invalid value '-5' in '-interpret-sil-max-steps=-5'
// WORD: error: invalid value 'ten' in '-interpret-sil-max-steps=ten'
// TOO-LARGE: error: invalid value '9223372036854775808' in '-interpret-sil-max-steps=9223372036854775808'
// NO-STEPS: error: invalid value '' in '-interpret-sil-max-steps='

//--- overlay.template
{"version": 0, "roots": [{"type": "file", "name": "VIRTUAL", "external-contents": "REAL"}]}

//--- exit.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

_ = putchar(53)
_ = putchar(10)

// EXIT:      5
// EXIT-NEXT: {{^}}exit status: 0{{$}}
// EXIT-NOT: {{.}}
// EXIT-NEXT: kind: "exit"
// EXIT-NEXT: category: "returned"
// EXIT-NEXT: instruction: null
// EXIT-NEXT: builtin: null
// EXIT-NEXT: function: "main"
// EXIT-NEXT: location: null
// EXIT-NEXT: message: "main returned 0"
// EXIT-NEXT: status: 0
// EXIT-NEXT: steps: {{[1-9][0-9]*}}

//--- broken.swift
let n: Int = "five"

//--- trap.swift
func add(_ a: Int8, _ b: Int8) -> Int8 {
  // TRAP: trap.swift:[[LINE:[0-9]+]]:[[COLUMN:[0-9]+]]: error: interpreted program trapped: arithmetic overflow
  a + b
}

_ = add(100, 100)

// TRAP:      {{^}}exit status: [[TRAP_STATUS]]{{$}}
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

// ABORT:      {{^}}exit status: 134{{$}}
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

// CLASS:      {{^}}exit status: 1{{$}}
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

// LIMIT:      {{^}}exit status: 1{{$}}
// LIMIT-NEXT: kind: "limitation"
// LIMIT-NEXT: category: "limit"
// LIMIT-NEXT: instruction: "{{[a-z_]+}}"
// LIMIT-NEXT: builtin: null
// LIMIT-NEXT: function: "main"
// LIMIT-NEXT: location: {"file": "limit.swift", "line": [[LINE]], "column": [[COLUMN]]}
// LIMIT-NEXT: message: "step limit of 100 reached"
// LIMIT-NEXT: status: null
// LIMIT-NEXT: steps: 100
