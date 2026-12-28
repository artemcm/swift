// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s --check-prefix=ERR < %t/err
// RUN: %FileCheck %s --check-prefix=OUT -DTRAP_STATUS=%trap-status < %t/out

// A failed `try!` on a typed throw calls swift_unexpectedErrorTyped, which
// is emitted into the client, so it has a body; the interpreter's shim still
// answers first and traps, as the runtime does. (The body would need to box
// the error and print it.)

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum Failure: Error { case odd }

func half(_ x: Int32) throws(Failure) -> Int32 {
  if x % 2 != 0 { throw .odd }
  return x / 2
}

_ = putchar(48 + (try! half(8)))
_ = putchar(10)
_ = putchar(48 + (try! half(3)))

// OUT:      {{^}}4{{$}}
// OUT-NEXT: {{^}}exit status: [[TRAP_STATUS]]{{$}}
// ERR: error: interpreted program trapped: Fatal error: 'try!' expression unexpectedly raised an error
