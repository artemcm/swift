// RUN: %target-run-simple-swift | %FileCheck %s
// RUN: %target-run-simple-swift(-O) | %FileCheck %s
// RUN: %target-run-simple-swift(-Xfrontend -enable-sil-opaque-values -Xfrontend -sil-verify-all) | %FileCheck %s
// RUN: %target-run-simple-swift(-O -Xfrontend -enable-sil-opaque-values -Xfrontend -sil-verify-all) | %FileCheck %s

// REQUIRES: executable_test

// Assigning an init accessor property after a delegating `self.init`. `self`
// is already initialized there, so the assignment calls the setter, not the
// init accessor. (Without a setter it's an error; see
// test/SILOptimizer/init_accessor_reinit_diagnostics.swift.)

struct Value {
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x)
    init { print("Value.x.init", newValue); _x = newValue }
    get { _x }
    set { print("Value.x.set", newValue); _x = newValue }
  }
  init(v: Int) { self.x = v }
  init() {
    self.init(v: 0)
    self.x = 1
  }
}

struct Generic<T> {
  var _x: T
  var x: T {
    @storageRestrictions(initializes: _x)
    init { print("Generic.x.init", newValue); _x = newValue }
    get { _x }
    set { print("Generic.x.set", newValue); _x = newValue }
  }
  init(v: T) { self.x = v }
  init(first: T, second: T) {
    self.init(v: first)
    self.x = second
  }
}

final class Object {
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x)
    init { print("Object.x.init", newValue); _x = newValue }
    get { _x }
    set { print("Object.x.set", newValue); _x = newValue }
  }
  init(v: Int) { self.x = v }
  convenience init() {
    self.init(v: 0)
    self.x = 1
  }
}

// CHECK: Value.x.init 0
// CHECK-NEXT: Value.x.set 1
// CHECK-NEXT: Value: 1
print("Value:", Value().x)

// CHECK-NEXT: Generic.x.init first
// CHECK-NEXT: Generic.x.set second
// CHECK-NEXT: Generic: second
print("Generic:", Generic(first: "first", second: "second").x)

// CHECK-NEXT: Object.x.init 0
// CHECK-NEXT: Object.x.set 1
// CHECK-NEXT: Object: 1
print("Object:", Object().x)
