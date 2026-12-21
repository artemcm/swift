// SIL diagnostics after a SILGen error. Legacy runs no SIL pass once SILGen
// has reported an error (performCompileStepsPostSILGenImpl), because the SIL
// may be incomplete. On demand, seeding emits every top-level body before any
// diagnostic pipeline runs, so whole-file lowering skips every pipeline after
// a SILGen error too. Single-root lowering skips only the components whose
// bodies reported one.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// A SILGen error in one function: no exclusivity diagnostic in the other,
// on either path.
// RUN: %target-swift-frontend -emit-sil -module-name M %t/WithError.swift \
// RUN:   -o /dev/null -verify
// RUN: %target-swift-frontend -emit-sil -module-name M %t/WithError.swift \
// RUN:   -o /dev/null -verify -Xllvm -sil-on-demand-emission

// Without it, the exclusivity diagnostic appears on both paths.
// RUN: %target-swift-frontend -emit-sil -module-name M %t/Clean.swift \
// RUN:   -o /dev/null -verify
// RUN: %target-swift-frontend -emit-sil -module-name M %t/Clean.swift \
// RUN:   -o /dev/null -verify -Xllvm -sil-on-demand-emission

// Single root: the root's own SILGen error leaves its component undiagnosed,
// so SILGen's error is the only one, as on the legacy path.
// RUN: %target-swift-frontend -emit-sil -module-name M %t/Root.swift \
// RUN:   -o /dev/null -verify
// RUN: %target-swift-frontend -emit-sil -module-name M %t/Root.swift \
// RUN:   -o /dev/null -verify -Xllvm -sil-on-demand-emission \
// RUN:   -Xllvm -sil-on-demand-root=aliased

//--- WithError.swift
func takesTwoInouts(_ a: inout Int, _ b: inout Int) {}
func readDuring(_ x: inout Int, _ f: () -> Int) { _ = f() }

func aliased() {
  var i = 7
  // expected-error@+2{{inout arguments are not allowed to alias each other}}
  // expected-note@+1{{previous aliasing argument}}
  takesTwoInouts(&i, &i)
}

func conflict() {
  var x = 0
  readDuring(&x) { x }
}

//--- Clean.swift
func readDuring(_ x: inout Int, _ f: () -> Int) { _ = f() }

func conflict() {
  var x = 0
  // expected-error@+2{{overlapping accesses to 'x', but modification requires exclusive access; consider copying to a local variable}}
  // expected-note@+1{{conflicting access is here}}
  readDuring(&x) { x }
}

//--- Root.swift
func takesTwoInouts(_ a: inout Int, _ b: inout Int) {}

func aliased() {
  var i = 7
  // expected-error@+2{{inout arguments are not allowed to alias each other}}
  // expected-note@+1{{previous aliasing argument}}
  takesTwoInouts(&i, &i)
}
