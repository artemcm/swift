// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -enable-experimental-feature BorrowAndMutateAccessors -sil-verify-all -verify -verify-additional-prefix default- %s
// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -enable-experimental-feature BorrowAndMutateAccessors -sil-verify-all -verify -verify-additional-prefix ov- -enable-sil-opaque-values %s
// RUN: %target-swift-emit-sil -enable-experimental-feature Lifetimes -enable-experimental-feature BorrowAndMutateAccessors -sil-verify-all -verify -verify-additional-prefix ov- -enable-sil-opaque-values -O %s

// REQUIRES: swift_feature_Lifetimes
// REQUIRES: swift_feature_BorrowAndMutateAccessors

// Switching on a @guaranteed_address borrow accessor (property or subscript)
// under opaque values projects the payload's address directly from
// value_to_address of the already-emitted borrow accessor apply.

public struct Payload<T: ~Copyable>: ~Copyable {
  public var t: T
}

public enum E<T: ~Copyable>: ~Copyable {
  case pair(Payload<T>, Int)
  case empty
}

@available(SwiftStdlib 6.2, *)
public func check<T: ~Copyable>(_ r: Ref<T>) -> Bool { true }

public struct Box<T: ~Copyable>: ~Copyable {
  var _o: T?

  public var p: T? { borrow { _o } }

  @available(SwiftStdlib 6.2, *)
  @_lifetime(borrow self)
  public func borrowPropRef() -> Ref<T>? {
    switch p {
    case .some(let x): return Ref(x)
    case .none: return nil
    }
  }

  // Calling a borrow accessor inside another borrow accessor wraps the inner
  // apply in unchecked_ownership; projecting through it avoids a store_borrow.
  @available(SwiftStdlib 6.2, *)
  public var borrowInsideBorrow: T? {
    borrow {
      switch p {
      case .some(let x):
        _ = check(Ref(x))
      case .none:
        break
      }
      return _o
    }
  }
}

public struct Inner<T: ~Copyable>: ~Copyable { var _o: E<T>? }
public struct Mid<T: ~Copyable>: ~Copyable {
  var _inner: Inner<T>
  public subscript(i: Int) -> Inner<T> { borrow { _inner } }
}
public struct Outer<T: ~Copyable>: ~Copyable {
  var _mid: Mid<T>
  public var mid: Mid<T> { borrow { _mid } }

  @available(SwiftStdlib 6.2, *)
  @_lifetime(borrow self)
  public func chainedBorrowSubFieldForceRef() -> Ref<T>? {
    switch mid[0]._o! {
    case .pair(let p, _): return Ref(p.t)
    case .empty: return nil
    }
  }
}

// Negative: a borrow accessor on a local struct cannot escape.
@available(SwiftStdlib 6.2, *)
@_lifetime(borrow other)
public func localBorrowPropRef<T: ~Copyable>(_ other: borrowing T?,
                                             _ make: () -> Box<T>) -> Ref<T>? {
  let b = make() // expected-default-error {{lifetime-dependent variable 'b' escapes its scope}}
                 // expected-ov-note@-1 {{it depends on the lifetime of variable 'b'}}
  switch b.p {
  case .some(let x): return Ref(x)
  // expected-default-note@-1 {{it depends on this scoped access to variable 'b'}}
  // expected-default-note@-2 {{this use causes the lifetime-dependent value to escape}}
  // expected-ov-error@-3 {{lifetime-dependent value escapes its scope}}
  // expected-ov-note@-4 {{this use causes the lifetime-dependent value to escape}}
  case .none: return nil
  }
}
