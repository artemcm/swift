// RUN: %empty-directory(%t)
// RUN: split-file --leading-lines %s %t
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/available.swift -module-name M -target %target-cpu-apple-macosx13.0 -diagnostic-style llvm > %t/available.out 2>&1
// RUN: %FileCheck %s --check-prefix=AVAILABLE < %t/available.out
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %t/unavailable.swift -module-name M -target %target-cpu-apple-macosx13.0 -diagnostic-style llvm > %t/unavailable.out 2>&1
// RUN: %FileCheck %s --check-prefix=UNAVAILABLE < %t/unavailable.out
// RUN: not %target-swift-frontend -interpret-sil %t/unreleased.swift -module-name M -target %target-cpu-apple-macosx13.0 -diagnostic-style llvm 2>&1 | %FileCheck %s --check-prefix=UNRELEASED
// RUN: %target-swift-frontend -interpret-sil %t/below.swift -module-name M -target %target-cpu-apple-macosx13.0 | %FileCheck %s --check-prefix=BELOW
// RUN: %target-swift-frontend -interpret-sil %t/library.swift -module-name M -target %target-cpu-apple-macosx13.0 -interpret-sil-trace=calls 2>&1 | %FileCheck %s --check-prefix=LIBRARY
// REQUIRES: OS=macosx

// An `if #available` or `if #unavailable` check above the deployment target
// is answered, in a native run, by the OS the program runs on, so the
// interpreter stops at it rather than answer for one OS. A check at or below
// the deployment target is true wherever the program runs (the mandatory
// pipeline folds it). An unreleased version (9999) is above every
// deployment target: macOS 27.4's library answers false, and the standard
// library's source can answer true. A library's own check keeps the
// deployment target's answer: before it reports a typed throw, the standard
// library checks for SwiftStdlib 6.0 (macOS 15), which is false at macOS 13
// and changes only what it reports to a debugger; and a back-deployment
// thunk for a newer library function calls the library's copy of it.

//--- available.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

_ = putchar(65)
_ = putchar(10)
// AVAILABLE: available.swift:[[@LINE+1]]:{{[0-9]+}}: error: cannot interpret program: OS version query of 14.0.0, above the deployment target, which the OS the program runs on answers
if #available(macOS 14, *) {
  _ = putchar(89)
}
// AVAILABLE: A
// AVAILABLE: {{^}}exit status: 1{{$}}

//--- unavailable.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func f() -> Int32 {
  // UNAVAILABLE: unavailable.swift:[[@LINE+1]]:{{[0-9]+}}: error: cannot interpret program: OS version query of 15.1.0, above the deployment target, which the OS the program runs on answers
  if #unavailable(macOS 15.1) {
    return 78
  }
  return 89
}
_ = putchar(f())
// UNAVAILABLE: note: in 'f'
// UNAVAILABLE: {{^}}exit status: 1{{$}}

//--- unreleased.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

// UNRELEASED: unreleased.swift:[[@LINE+1]]:{{[0-9]+}}: error: cannot interpret program: OS version query of 9999.0.0, above the deployment target, which the OS the program runs on answers
if #available(macOS 9999, *) {
  _ = putchar(89)
}

//--- below.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

if #available(macOS 12, *) {
  _ = putchar(89)
} else {
  _ = putchar(78)
}
if #unavailable(macOS 13) {
  _ = putchar(89)
} else {
  _ = putchar(78)
}
_ = putchar(10)
// BELOW: YN

//--- library.swift
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum E: Error { case failed }

func fail() throws(E) -> Int32 {
  throw .failed
}

do {
  _ = try fail()
} catch {
  _ = putchar(67)
}
_ = putchar(ByteOrder.native == .littleEndian ? 76 : 66)
_ = putchar(10)
// LIBRARY:      call '_willThrowTyped'
// LIBRARY-NEXT: call @$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF(15, 0, 0) [shim]
// LIBRARY-NEXT: return @$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF = 0
// LIBRARY:      call @$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF(27, 0, 0) [shim]
// LIBRARY-NEXT: return @$ss26_stdlib_isOSVersionAtLeastyBi1_Bw_BwBwtF = 0
// LIBRARY:      CL
// LIBRARY-NOT:  error
