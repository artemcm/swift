// RUN: %target-run-simple-swift | %FileCheck %s

// REQUIRES: executable_test

// Init accessors under definite initialization. The same program and CHECK
// lines run under lifetime resolution in
// init_accessors_lifetime_resolution_enabled.swift, which is expected to fail
// for now.
//
// SE-0400: before all of `self` is initialized, an assignment to a property
// with an init accessor calls the init accessor; afterwards it calls the
// setter. Each initializer below assigns twice, so it must print `init`,
// then `set`.

// No `initializes`.
struct NoInitializes {
  var x: Int
  var p: Int {
    init { print("NoInitializes.p.init", newValue) }
    get { x }
    set { print("NoInitializes.p.set", newValue) }
  }
  init() {
    self.x = 0
    self.p = 1
    self.p = 2
  }
}

struct One {
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x)
    init { print("One.x.init", newValue); _x = newValue }
    get { _x }
    set { print("One.x.set", newValue); _x = newValue }
  }
  init(v: Int) {
    self.x = v
    self.x = v + 1
  }
}

struct WithAccesses {
  var scale: Int
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x, accesses: scale)
    init { print("WithAccesses.x.init", newValue); _x = newValue * scale }
    get { _x / scale }
    set { print("WithAccesses.x.set", newValue); _x = newValue * scale }
  }
  init(v: Int) {
    self.scale = 10
    self.x = v
    self.x = v + 1
  }
}

final class Box {
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x)
    init { print("Box.x.init", newValue); _x = newValue }
    get { _x }
    set { print("Box.x.set", newValue); _x = newValue }
  }
  init(v: Int) {
    self.x = v
    self.x = v + 1
  }
}

// Property wrappers go through `assign_or_init` as well.
@propertyWrapper
struct Logged<Value> {
  var wrappedValue: Value {
    didSet { print("Logged.set", wrappedValue) }
  }
  init(wrappedValue: Value) {
    print("Logged.init", wrappedValue)
    self.wrappedValue = wrappedValue
  }
}

struct Wrapped {
  @Logged var w: Int
  init(v: Int) {
    self.w = v
    self.w = v + 1
  }
}

_ = NoInitializes()
// CHECK:      NoInitializes.p.init 1
// CHECK-NEXT: NoInitializes.p.set 2

print("one", One(v: 1).x)
// CHECK-NEXT: One.x.init 1
// CHECK-NEXT: One.x.set 2
// CHECK-NEXT: one 2

print("withAccesses", WithAccesses(v: 1).x)
// CHECK-NEXT: WithAccesses.x.init 1
// CHECK-NEXT: WithAccesses.x.set 2
// CHECK-NEXT: withAccesses 2

print("box", Box(v: 1).x)
// CHECK-NEXT: Box.x.init 1
// CHECK-NEXT: Box.x.set 2
// CHECK-NEXT: box 2

print("wrapped", Wrapped(v: 1).w)
// CHECK-NEXT: Logged.init 1
// CHECK-NEXT: Logged.set 2
// CHECK-NEXT: wrapped 2
