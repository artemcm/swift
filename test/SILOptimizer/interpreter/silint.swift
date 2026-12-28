// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %silint -target %target-triple -sdk %sdk %s -module-name M > %t/run.out 2> %t/run.err
// RUN: %FileCheck %s --check-prefix=OUT < %t/run.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/run.err
// RUN: %{python} %S/Inputs/exit_status.py %silint -target %target-triple -sdk %sdk %s -module-name M -D TRAP > %t/trap.out 2> %t/trap.err
// RUN: %FileCheck %s --check-prefix=TRAP-OUT -DTRAP_STATUS=%trap-status < %t/trap.out
// RUN: %FileCheck %s --check-prefix=TRAP-ERR < %t/trap.err
// RUN: %swift_frontend_plain --driver-mode=silint -target %target-triple -sdk %sdk %s -module-name M | %FileCheck %s --check-prefix=OUT-ONLY

// Without -sdk, SDKROOT; then, for a macOS target, what xcrun reports.
// RUN: env SDKROOT=%sdk %silint -target %target-triple %s -module-name M -D DARWIN | %FileCheck %s --check-prefix=OUT-ONLY
// RUN: %empty-directory(%t/bin)
// RUN: echo '#!/bin/sh' > %t/bin/xcrun
// RUN: echo 'echo %t/no-such-sdk' >> %t/bin/xcrun
// RUN: chmod +x %t/bin/xcrun
// RUN: env -u SDKROOT PATH=%t/bin %silint %s -module-name M > %t/xcrun.out 2> %t/xcrun.err
// RUN: %FileCheck %s --check-prefix=OUT-ONLY < %t/xcrun.out
// RUN: %FileCheck %s --check-prefix=FALLBACK < %t/xcrun.err

// REQUIRES: OS=macosx

// silint runs a program by interpreting its SIL, as swift-frontend
// -interpret-sil does: the program's output goes to stdout, and silint exits
// with the program's exit status. (swift-frontend --driver-mode=silint is
// silint without the symlink.) If the arguments give no SDK, silint finds
// one as `swift` does to run a script: SDKROOT, or for a macOS target the
// SDK xcrun reports. Built with -D DARWIN, the program uses DarwinBoolean,
// from Darwin's Swift overlay, which the frontend finds only in an SDK given
// as -sdk: its Clang importer reads SDKROOT, but the frontend does not.

#if DARWIN
import Darwin
let first: Int32 = DarwinBoolean(true).boolValue ? 72 : 0
#else
@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32
let first: Int32 = 72
#endif

func bump(_ value: Int) -> Int { value + 1 }

_ = putchar(first)  // H
_ = putchar(105)  // i
_ = putchar(10)
#if TRAP
_ = bump(Int.max)
#endif

// OUT:      {{^}}Hi{{$}}
// OUT-NEXT: {{^}}exit status: 0{{$}}
// OUT-NOT:  {{.}}
// QUIET-NOT: {{.}}

// TRAP-OUT:      {{^}}Hi{{$}}
// TRAP-OUT-NEXT: {{^}}exit status: [[TRAP_STATUS]]{{$}}
// TRAP-ERR: error: interpreted program trapped: arithmetic overflow

// OUT-ONLY: {{^}}Hi{{$}}
// OUT-ONLY-NOT: {{.}}
// FALLBACK: warning: no such sysroot directory: '{{.*}}no-such-sdk'
