// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -sil-verify-all -verify -verify-additional-prefix default- %s
// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -sil-verify-all -verify -verify-additional-prefix ov- -enable-sil-opaque-values %s
// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -sil-verify-all -verify -verify-additional-prefix ov- -enable-sil-opaque-values -O %s

// REQUIRES: swift_feature_Lifetimes

// A borrowed pattern binding of an address-only payload, passed to a parameter
// that depends on its address (Ref.init's `borrow address_for_deps`), must depend
// on the payload's storage inside the subject's storage root rather than a
// temporary alloc_stack + store_borrow. Optional.ref in the standard library has
// this shape.
//
// Related files:
//   addressable_pattern_binding_borrow_accessor_opaque_values.swift (borrow accessors/subscripts)
//   addressable_pattern_binding_resilient_opaque_values.swift (resilient enums)

public struct Payload<T: ~Copyable>: ~Copyable {
  public var t: T
  public var n: Int
}

public enum E<T: ~Copyable>: ~Copyable {
  case one(T)
  case pair(T, Int)
  case wrapped(Payload<T>)
  case none
}

public struct NC: ~Copyable {
  public var i = 0
}

public struct Box<T: ~Copyable>: ~Copyable {
  public var o: T?

  @available(SwiftStdlib 6.2, *)
  public var memberSubjectRef: Ref<T>? {
    @_lifetime(borrow self)
    get {
      switch self.o {
      case .some(let x): return Ref(x)
      case .none: return nil
      }
    }
  }
}

@available(SwiftStdlib 6.2, *)
public func touch<T: ~Copyable>(_ r: Ref<T>) -> Bool { true }

// MARK: - Borrowing parameter and `self` subjects.

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func payloadRef<T: ~Copyable>(_ o: borrowing T?) -> Ref<T>? {
  switch o {
  case .some(let x): return Ref(x)
  case .none: return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func forceUnwrappedSubjectRef<T: ~Copyable>(_ o: borrowing T??) -> Ref<T>? {
  switch o! {
  case .some(let x): return Ref(x)
  case .none: return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func nestedPayloadRef<T: ~Copyable>(_ o: borrowing E<T>?) -> Ref<T>? {
  switch o {
  case .some(.one(let x)): return Ref(x)
  default: return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func nestedSwitchRef<T: ~Copyable>(_ o: borrowing E<T>?) -> Ref<T>? {
  switch o {
  case .some(let e):
    switch e {
    case .one(let y): return Ref(y)
    default: return nil
    }
  case nil:
    return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func guardedPayloadRef<T: ~Copyable>(_ o: borrowing T?) -> Ref<T>? {
  switch o {
  case .some(let x) where touch(Ref(x)): return Ref(x)
  default: return nil
  }
}

extension Optional where Wrapped: ~Copyable {
  // The shape of Optional.ref in the standard library.
  @available(SwiftStdlib 6.2, *)
  public var selfPayloadRef: Ref<Wrapped>? {
    @_lifetime(borrow self)
    get {
      switch self {
      case .some(let wrapped): return Ref(wrapped)
      case .none: return nil
      }
    }
  }
}

extension E where T: ~Copyable {
  @available(SwiftStdlib 6.2, *)
  public var pairRef: Ref<T>? {
    @_lifetime(borrow self)
    get {
      switch self {
      case .pair(let x, _): return Ref(x)
      default: return nil
      }
    }
  }

  @available(SwiftStdlib 6.2, *)
  public var wrappedFieldRef: Ref<T>? {
    @_lifetime(borrow self)
    get {
      switch self {
      case .wrapped(let p): return Ref(p.t)
      default: return nil
      }
    }
  }
}

// MARK: - Controls (loadable payload and destructive multi-payload enum).

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow o)
public func loadablePayloadRef(_ o: borrowing NC?) -> Ref<NC>? {
  switch o {
  case .some(let x): return Ref(x)
  case .none: return nil
  }
}

public enum Two: ~Copyable {
  case a(NC)
  case b(NC)
}

public enum MixedTwo<T: ~Copyable>: ~Copyable {
  case two(Two)
  case t(T)
}

extension MixedTwo where T: ~Copyable {
  @available(SwiftStdlib 6.2, *)
  public var destructiveStepUse: Bool {
    switch self {
    case .two(.a(let y)): return touch(Ref(y))
    default: return false
    }
  }
}

// MARK: - Real escapes stay diagnosed.

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow other)
public func localSubjectRef<T: ~Copyable>(_ other: borrowing T?,
                                          _ make: () -> T?) -> Ref<T>? {
  let local = make() // expected-default-error {{lifetime-dependent variable 'local' escapes its scope}}
                     // expected-ov-note@-1 {{it depends on the lifetime of variable 'local'}}
  switch local {
  case .some(let x): return Ref(x)
  // expected-default-note@-1 {{it depends on this scoped access to variable 'local'}}
  // expected-default-note@-2 {{this use causes the lifetime-dependent value to escape}}
  // expected-ov-error@-3 {{lifetime-dependent value escapes its scope}}
  // expected-ov-note@-4 {{this use causes the lifetime-dependent value to escape}}
  case .none: return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow other)
public func varSubjectRef<T: ~Copyable>(_ other: borrowing T?,
                                        _ make: () -> T?) -> Ref<T>? {
  var v = make() // expected-default-error {{lifetime-dependent variable 'v' escapes its scope}}
  v = make()
  switch v {
  case .some(let x): return Ref(x)
  // expected-default-note@-1 {{it depends on this scoped access to variable 'v'}}
  // expected-default-note@-2 {{this use causes the lifetime-dependent value to escape}}
  // expected-ov-note@-3 {{it depends on this scoped access to variable 'v'}}
  // expected-ov-note@-4 {{this use causes the lifetime-dependent value to escape}}
  // expected-ov-error@-5 {{lifetime-dependent value escapes its scope}}
  case .none: return nil
  }
}

@available(SwiftStdlib 6.2, *)
@_lifetime(borrow other)
public func consumingSwitchRef<T: ~Copyable>(_ other: borrowing T?,
                                             _ o: consuming T?) -> Ref<T>? {
  switch consume o {
  case .some(let x): return Ref(x)
  // expected-default-error@-1 {{lifetime-dependent variable 'x' escapes its scope}}
  // expected-default-note@-2 {{this use causes the lifetime-dependent value to escape}}
  // expected-default-note@-3 {{it depends on this scoped access to variable 'x'}}
  // expected-ov-note@-4 {{it depends on this scoped access to variable 'x'}}
  case .none: return nil
  }
} // expected-ov-error {{lifetime-dependent value escapes its scope}}
  // expected-ov-note@-1 {{this use causes the lifetime-dependent value to escape}}
