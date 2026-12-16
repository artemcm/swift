// @_transparent bodies in a secondary file, lowered on demand. Upstream
// #95070 treats every secondary-file body as skipped, except the
// @_transparent ones that on-demand SILGen inlines across primary files.
// Initializers, accessors, methods, and bodies with closures all inline.
// Every other secondary body stays unchecked: brokenSecondary's type error is
// never diagnosed, as on the legacy path (Broken.swift joins only the SIL runs).
//
// A closure of an inlined body is private to its own file, so the caller's
// unit keeps its own private copy instead of a declaration that no object
// defines. With a declaration, main.o fails to link.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// RUN: %target-swift-frontend -emit-sil -module-name M -sil-verify-all \
// RUN:   -primary-file %t/main.swift %t/Helper.swift %t/Broken.swift \
// RUN:   -Xllvm -sil-on-demand-emission | %FileCheck %s
// RUN: %target-swift-frontend -emit-sil -module-name M -sil-verify-all \
// RUN:   -primary-file %t/main.swift %t/Helper.swift %t/Broken.swift \
// RUN:   | %FileCheck %s --check-prefix=LEGACY

// Both units on demand, linked and run against legacy.
// RUN: %target-swift-frontend -c -module-name M -primary-file %t/main.swift \
// RUN:   %t/Helper.swift -o %t/main.ondemand.o -Xllvm -sil-on-demand-emission
// RUN: %target-swift-frontend -c -module-name M %t/main.swift \
// RUN:   -primary-file %t/Helper.swift -o %t/Helper.ondemand.o \
// RUN:   -Xllvm -sil-on-demand-emission
// RUN: %target-swift-frontend -c -module-name M -primary-file %t/main.swift \
// RUN:   %t/Helper.swift -o %t/main.legacy.o
// RUN: %target-swift-frontend -c -module-name M %t/main.swift \
// RUN:   -primary-file %t/Helper.swift -o %t/Helper.legacy.o
// RUN: %target-build-swift %t/main.ondemand.o %t/Helper.ondemand.o -o %t/ondemand.out
// RUN: %target-build-swift %t/main.legacy.o %t/Helper.legacy.o -o %t/legacy.out
// RUN: %target-codesign %t/ondemand.out
// RUN: %target-codesign %t/legacy.out
// RUN: %target-run %t/ondemand.out > %t/ondemand.txt
// RUN: %target-run %t/legacy.out > %t/legacy.txt
// RUN: diff %t/legacy.txt %t/ondemand.txt
// RUN: %FileCheck %s --check-prefix=OUT < %t/ondemand.txt

// REQUIRES: executable_test

// OUT: 6 -2 5 4 4

// LEGACY-LABEL: sil hidden @$s1M7useInityS2iF :
// LEGACY:         function_ref @$s1M3BoxV8doublingACSi_tcfC
// LEGACY-LABEL: sil hidden @$s1M10useClosureyS2iF :
// LEGACY:         function_ref @$s1M10applyTwiceyS2iF

// CHECK-LABEL: sil hidden @$s1M7useInityS2iF :
// CHECK-NOT:     function_ref
// CHECK:       } // end sil function '$s1M7useInityS2iF'
// CHECK-LABEL: sil hidden @$s1M9useGetterySiAA3BoxVF :
// CHECK-NOT:     function_ref
// CHECK:       } // end sil function '$s1M9useGetterySiAA3BoxVF'
// CHECK-LABEL: sil hidden @$s1M9useMethodySiAA3BoxVF :
// CHECK-NOT:     function_ref
// CHECK:       } // end sil function '$s1M9useMethodySiAA3BoxVF'
// CHECK-LABEL: sil hidden @$s1M10useClosureyS2iF :
// CHECK-NOT:     function_ref @$s1M10applyTwiceyS2iF
// CHECK:         function_ref @$s1M10applyTwiceyS2iFS2icfU_
// CHECK:       } // end sil function '$s1M10useClosureyS2iF'

// The non-transparent helper stays a declaration.
// CHECK: sil hidden_external @$s1M12opaqueHelperyS2iF :
// The closure is a private definition here too.
// CHECK: sil private [closure] @$s1M10applyTwiceyS2iFS2icfU_ :

//--- main.swift

func useInit(_ x: Int) -> Int { Box(doubling: x).raw }
func useGetter(_ b: Box) -> Int { b.negated }
func useMethod(_ b: Box) -> Int { b.plus(3) }
func useClosure(_ x: Int) -> Int { applyTwice(x) }
func useOpaque(_ x: Int) -> Int { opaqueHelper(x) }

let n = CommandLine.arguments.count + 2
print(useInit(n), useGetter(Box(raw: 2)), useMethod(Box(raw: 2)),
      useClosure(2), useOpaque(n))

//--- Helper.swift

struct Box {
  var raw: Int
  init(raw: Int) { self.raw = raw }
  @_transparent init(doubling x: Int) { raw = x * 2 }
  @_transparent var negated: Int { -raw }
  @_transparent func plus(_ y: Int) -> Int { raw + y }
}

@_transparent
func applyTwice(_ x: Int) -> Int {
  let f = { (y: Int) in y + 1 }
  return f(f(x))
}

func opaqueHelper(_ x: Int) -> Int { x + 1 }

//--- Broken.swift

func brokenSecondary() -> Int {
  let s: String = 42
  return s.count
}
