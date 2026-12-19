// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -interpret-sil %s -module-name M 2> %t/none.txt
// RUN: %FileCheck %s --check-prefix=NONE --allow-empty < %t/none.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=calls 2> %t/calls.txt
// RUN: %FileCheck %s --check-prefix=CALLS < %t/calls.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=blocks 2> %t/blocks.txt
// RUN: %FileCheck %s --check-prefix=BLOCKS < %t/blocks.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=insts 2> %t/insts.txt
// RUN: %FileCheck %s --check-prefix=INSTS < %t/insts.txt
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=memory 2> %t/memory.txt
// RUN: %FileCheck %s --check-prefix=MEMORY < %t/memory.txt
// RUN: not %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=bogus 2>&1 | %FileCheck %s --check-prefix=BOGUS

// Each trace level, from calls down to memory operations. Lines start with
// the step number and are indented by call depth.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func twice(_ x: Int) -> Int { x + x }
func pick(_ b: Bool) -> Int { b ? 1 : 2 }
func no() -> Bool { false }

let r = twice(21) + pick(no())
_ = putchar(Int32(48 + r % 10))

// NONE-NOT: {{.}}

// CALLS:      {{^#[0-9]+ +}}call 'twice'((21)) [body]
// CALLS-NEXT: {{^#[0-9]+ +}}return 'twice' = (42)
// CALLS-NEXT: {{^#[0-9]+ +}}call 'no'() [body]
// CALLS-NEXT: {{^#[0-9]+ +}}return 'no' = (0)
// CALLS-NEXT: {{^#[0-9]+ +}}call 'pick'((0)) [body]
// CALLS-NEXT: {{^#[0-9]+ +}}return 'pick' = (2)
// CALLS-NEXT: {{^#[0-9]+ +}}call 'putchar'((52)) [shim]
// CALLS-NEXT: {{^#[0-9]+ +}}out "4"
// CALLS-NEXT: {{^#[0-9]+ +}}return 'putchar' = (52)
// CALLS-NEXT: {{^#[0-9]+ +}}return @main = (0)
// CALLS-NOT:  bb

// BLOCKS:      {{^#0 +}}bb0(%0 = <argument 0 of main>, %1 = <argument 1 of main>)
// BLOCKS-NEXT: {{^#1 +}}call 'twice'((21)) [body]
// BLOCKS-NEXT: {{^#1 +}}bb0(%0 = (21))
// BLOCKS:      {{^#[0-9]+ +}}call 'pick'((0)) [body]
// BLOCKS-NEXT: {{^#[0-9]+ +}}bb0(%0 = (0))
// BLOCKS-NEXT: {{^#[0-9]+ +}}bb2()
// BLOCKS-NEXT: {{^#[0-9]+ +}}bb3(%10 = (2))
// BLOCKS-NEXT: {{^#[0-9]+ +}}return 'pick' = (2)
// BLOCKS-NOT:  integer_literal

// INSTS:      call 'pick'((0)) [body]
// INSTS-NEXT:   bb0(%0 = (0))
// INSTS-NEXT:   debug_value %0 : $Bool, let, name "b", argno 1
// INSTS-NEXT:   %2 = struct_extract %0 : $Bool, #Bool._value  // 0
// INSTS-NEXT:   cond_br %2, bb1, bb2
// INSTS-NEXT:   bb2()
// INSTS-NEXT:   %7 = integer_literal $Builtin.Int64, 2  // 2
// INSTS-NEXT:   %8 = struct $Int (%7 : $Builtin.Int64)  // (2)
// INSTS-NEXT:   br bb3(%8 : $Int)
// INSTS-NEXT:   bb3(%10 = (2))
// INSTS-NEXT:   return %10 : $Int
// INSTS-NEXT: return 'pick' = (2)
// INSTS-NOT:  alloc #

// MEMORY:      alloc_global @$s1M1rSivp
// MEMORY-NEXT: alloc #1 global @$s1M1rSivp
// MEMORY:      write #1 = (44)

// BOGUS: error: invalid value 'bogus' in '-interpret-sil-trace=bogus'
