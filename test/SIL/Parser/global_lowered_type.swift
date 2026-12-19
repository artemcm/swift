// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil -Onone %s -module-name M -o %t/m.sil
// RUN: %target-sil-opt %t/m.sil -module-name M | %FileCheck %s

// A sil_global has its declaration's lowered type, which differs from the
// declaration's formal type for a function type. The SIL parser must still
// find the declaration, so that the printed SIL parses again.

// CHECK: sil_global hidden [let] @$s1M6adjustyS2icvp : $@callee_guaranteed (Int) -> Int
let adjust: (Int) -> Int = { $0 + 1 }

// CHECK: sil_global hidden @$s1M7handlerS2i_SitcSgvp : $Optional<@callee_guaranteed (Int, Int) -> Int>
var handler: ((Int, Int) -> Int)? = nil

// CHECK: sil_global hidden [let] @$s1M5countSivp : $Int
let count = adjust(41)
