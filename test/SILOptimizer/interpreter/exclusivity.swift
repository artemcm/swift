// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm > %t/checked.out 2> %t/checked.err
// RUN: %FileCheck %s --check-prefix=CHECKED-OUT < %t/checked.out
// RUN: %FileCheck %s --check-prefix=CHECKED-ERR < %t/checked.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -enforce-exclusivity=unchecked > %t/unchecked.out 2> %t/unchecked.err
// RUN: %FileCheck %s --check-prefix=UNCHECKED < %t/unchecked.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/unchecked.err

// Accesses that the compiler cannot prove exclusive are marked [dynamic]
// and checked at run time. The interpreter checks them as the runtime does,
// so a program that stops natively with "Simultaneous accesses" stops here
// too, with the status of the runtime's abort(); with
// -enforce-exclusivity=unchecked it runs on.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

var counter: Int32 = 0

func bump(_ x: inout Int32) {
  counter += 1
  x += 1
}

func read(_ x: Int32) -> Int32 { x + counter }

// Reads that do not overlap a modification are fine.
_ = putchar(48 + read(counter))
// A modification of `counter` while `bump` holds it inout.
bump(&counter)
_ = putchar(48 + counter)
_ = putchar(10)

// The program stops after its first putchar, before any newline, so the
// status shares the line with the "0".
// CHECKED-OUT:     {{^}}0exit status: 134{{$}}
// CHECKED-OUT-NOT: {{.}}
// CHECKED-ERR:     exclusivity.swift:{{[0-9]+}}:{{[0-9]+}}: error: interpreted program trapped: Simultaneous accesses to #{{[0-9]+}}, but modification requires exclusive access
// CHECKED-ERR:     note: in 'bump'

// UNCHECKED:      {{^}}02{{$}}
// UNCHECKED-NEXT: {{^}}exit status: 0{{$}}
// UNCHECKED-NOT:  {{.}}

// QUIET-NOT:      {{.}}
