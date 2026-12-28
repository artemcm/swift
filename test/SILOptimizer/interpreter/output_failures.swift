// RUN: %{python} %S/Inputs/broken_stdout.py unwritable %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm 2>&1 | %FileCheck %s --check-prefix=UNWRITABLE
// RUN: %{python} %S/Inputs/broken_stdout.py pipe %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm 2>&1 | %FileCheck %s --check-prefix=PIPE

// Output the interpreter cannot write stops the run: what a native program
// does then depends on its buffering, and on how it takes a failed write
// (it can ignore what putchar returns; SIGPIPE ends it, when the reader of
// a pipe has gone, at the next write that reaches the pipe).

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

_ = putchar(104)
_ = putchar(10)

// UNWRITABLE: output_failures.swift:[[@LINE-2]]:5: error: cannot interpret program: the program's output cannot be written: Bad file descriptor
// UNWRITABLE: {{^}}exit status: 1{{$}}
// PIPE: output_failures.swift:[[@LINE-4]]:5: error: cannot interpret program: the program's output cannot be written: Broken pipe
// PIPE: {{^}}exit status: 1{{$}}
