// RUN: not %target-swift-frontend -interpret-sil -parse-stdlib %s -module-name M 2>&1 | %FileCheck %s
// REQUIRES: objc_interop

// A C-compatible enum's tag differs between a generic and a direct
// getEnumTag in compiled code, so the interpreter stops. (enum_tag.swift
// has the tags of native enums.)

import Swift

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func tag<T>(_ value: T) -> Int32 {
  Int32(Builtin.getEnumTag(value))
}

@objc enum C: Int32 { case a = 5, b = 3 }
_ = putchar(48 + tag(C.a))

// CHECK: error: cannot interpret program: the runtime tag of case 0 of C is not known
