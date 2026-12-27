// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: %target-swift-frontend -emit-module -enable-library-evolution -module-name Lib %t/Lib.swift -o %t/Lib.swiftmodule
// RUN: not %target-swift-frontend -interpret-sil -parse-stdlib -I %t %t/main.swift -module-name M 2>&1 | %FileCheck %s

// Compiled code asks a resilient enum's value witnesses for its tag, so the
// tag is that of the library the program loads, which need not be the
// module the interpreter reads: the library can have cases the module does
// not. The interpreter stops. (enum_tag.swift has the tags of other enums.)

//--- Lib.swift
public enum R {
  case a
  case b(Int)
}

//--- main.swift
import Swift
import Lib

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func tag<T>(_ value: T) -> Int32 {
  Int32(Builtin.getEnumTag(value))
}

_ = putchar(48 + tag(R.b(1)))

// CHECK: error: cannot interpret program: the runtime tag of case 1 of R is not known
