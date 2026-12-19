// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil -Onone -sil-stop-optzns-before-lowering-ownership %s -module-name M -o %t/M.sil
// RUN: %target-swift-frontend -interpret-sil %s -module-name M -interpret-sil-trace=blocks -interpret-sil-trace-function=pick 2> %t/trace.txt
// RUN: cat %t/M.sil %t/trace.txt | %FileCheck %s

// A value's %N in a trace is its %N in printed SIL, including after
// instructions without results, which the printer numbers too.

func pick(_ b: Bool) -> Int { b ? 1 : 2 }
_ = pick(false)

// CHECK-LABEL: sil hidden [ossa] @$s1M4pickySiSbF
// CHECK:       bb3([[ARG:%[0-9]+]] : $Int):
// CHECK:       call 'pick'((0)) [body]
// CHECK:         bb3([[ARG]] = (2))
