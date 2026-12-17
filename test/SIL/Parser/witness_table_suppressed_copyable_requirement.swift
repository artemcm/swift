// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil -Onone %s -module-name M -o %t/m.sil
// RUN: %target-sil-opt %t/m.sil -module-name M | %FileCheck %s

// The SIL of a conformance to a protocol that suppresses Copyable, such as
// Hashable, prints each requirement's formal type, with a Self parameter of
// default ownership. The SIL parser must accept it, so that the printed SIL
// parses again. (In Swift source, such a parameter needs an ownership.)

enum Direction: Int {
  case north = 1, east
}

func hash(_ d: Direction) -> Int { d.hashValue }

// CHECK-LABEL: sil_witness_table hidden Direction: Hashable module M {
// CHECK:         method #Hashable.hashValue!getter: <Self where Self : Hashable, Self : ~Copyable, Self : ~Escapable> (Self) -> () -> Int : @$s1M9DirectionOSHAASH9hashValueSivgTW
