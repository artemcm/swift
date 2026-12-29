// RUN: %empty-directory(%t)
// RUN: split-file --leading-lines %s %t
// RUN: %target-swift-frontend -interpret-sil %t/values.swift -module-name M -sil-output-path %t/run.sil | %FileCheck %s
// RUN: %FileCheck --check-prefix=SIL %s < %t/run.sil
// RUN: not %target-swift-frontend -interpret-sil %t/mutex.swift -module-name M -target %target-cpu-apple-macosx15.0 -diagnostic-style llvm 2>&1 | %FileCheck --check-prefix=MUTEX %s
// REQUIRES: OS=macosx

// The importer's init() of a C struct, and Double() and Float(), are
// builtin "zeroInitializer" of a value: all zero bits, here os_unfair_lock_s
// with its 32-bit field, and 0.0 of each width. Expected output from native
// `swiftc -Onone`. A Mutex starts with an os_unfair_lock(), so its first
// stop is now the builtin after that one, prepareInitialization.

// CHECK: {{^}}YYYY{{$}}
// CHECK-NOT: {{.}}

// SIL-DAG: builtin "zeroInitializer"() : $os_unfair_lock_s
// SIL-DAG: builtin "zeroInitializer"() : $Builtin.FPIEEE64
// SIL-DAG: builtin "zeroInitializer"() : $Builtin.FPIEEE32

// MUTEX:     mutex.swift:{{[0-9]+}}:{{[0-9]+}}: error: cannot interpret program: builtin not implemented: `{{%[0-9]+}} = builtin "prepareInitialization"
// MUTEX-NOT: zeroInitializer

//--- values.swift
import Darwin

@_silgen_name("putchar")
func putByte(_ c: Int32) -> Int32

func say(_ b: Bool) { _ = putByte(b ? 89 : 78) }

func run() {
  let lock = os_unfair_lock()
  say(lock._os_unfair_lock_opaque == 0)
  say(Double() == 0)
  say(Double().sign == .plus)
  say(Float() == 0)
  _ = putByte(10)
}

run()

//--- mutex.swift
import Synchronization

@_silgen_name("putchar")
func putByte(_ c: Int32) -> Int32

let m = Mutex(65)
_ = putByte(Int32(m.withLock { $0 }))
_ = putByte(10)
