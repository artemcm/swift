// RUN: %empty-directory(%t)
// RUN: split-file --leading-lines %s %t
// RUN: %target-swift-frontend -interpret-sil %t/generic.swift -module-name M | %FileCheck %s --check-prefix=GENERIC
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/top_level.swift -parse-as-library -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s --check-prefix=TOP-OUT -DTRAP_STATUS=%trap-status < %t/out
// RUN: %FileCheck %s --check-prefix=TOP-ERR < %t/err

// Typed throws whose error is indirect. The error of a generic `throws(T)`
// is an indirect error result (`@error_indirect`): the callee writes it
// there and ends with throw_addr, and the caller's try_apply continues at
// its error block with no block argument. A typed error thrown out of a
// `@main` type's `main() throws(E)` (top-level code) calls
// _errorInMainTyped, which is emitted into the client and which the
// interpreter's shim answers first, trapping as the runtime does. Expected
// output from native `swiftc -Onone` (the native trap message also prints
// the error, which the interpreter cannot describe yet).

//--- generic.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Code: Error { var value: Int32 }
enum Mark: Error { case a, b(Int32) }

func fail<T: Error>(_ error: T, _ go: Bool) throws(T) -> Int32 {
  if go { throw error }
  return 7
}

// A second throw_addr, in another generic function, which passes the
// error of its callee on, with an enum payload in it.
func pass<T: Error>(_ error: T, _ go: Bool) throws(T) -> Int32 {
  let r = try fail(error, go)
  return r + 1
}

func caught(_ go: Bool) -> Int32 {
  do {
    return try fail(Code(value: 66), go)
  } catch {
    return error.value
  }
}

func passed(_ go: Bool) -> Int32 {
  do {
    return try pass(Mark.b(67), go)
  } catch {
    if case .b(let v) = error { return v }
    return 0
  }
}

_ = putchar(caught(true))          // B: the thrown Code
_ = putchar(caught(false) + 60)    // C: 7 + 60
_ = putchar(passed(true))          // C: the payload of .b
_ = putchar(passed(false) + 60)    // D: 8 + 60
_ = putchar(10)

// GENERIC: {{^}}BCCD{{$}}

//--- top_level.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

struct Err: Error { var value: Int32 }

func check(_ v: Int32) throws(Err) {
  if v > 1 { throw Err(value: v) }
}

@main
struct Main {
  static func main() throws(Err) {
    _ = putchar(65)
    _ = putchar(10)
    try check(2)
    _ = putchar(66)
  }
}

// TOP-OUT:      {{^}}A{{$}}
// TOP-OUT-NEXT: exit status: [[TRAP_STATUS]]
// TOP-ERR: error: interpreted program trapped: Fatal error: Error raised at top level{{$}}
