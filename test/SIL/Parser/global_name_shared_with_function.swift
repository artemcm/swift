// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil -Onone %s -module-name M -o %t/m.sil
// RUN: %target-sil-opt %t/m.sil -module-name M | %FileCheck %s

// A global may share its base name with a function. Looking up the
// sil_global's declaration by that name finds both, and the parser must
// skip the function.

func foo(_ x: Int) -> Int { x }
var foo = 1

func use() -> Int { foo + foo(2) }

// CHECK: sil_global hidden @$s1M3fooSivp : $Int
