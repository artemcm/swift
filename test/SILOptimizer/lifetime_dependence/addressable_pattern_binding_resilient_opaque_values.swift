// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: %target-swift-frontend -emit-module -enable-library-evolution -enable-experimental-feature Lifetimes -module-name Lib -o %t/Lib.swiftmodule %t/Lib.swift
// RUN: %target-swift-emit-sil -I %t -enable-experimental-feature Lifetimes -sil-verify-all -verify -verify-additional-prefix default- %t/main.swift
// RUN: %target-swift-emit-sil -I %t -enable-experimental-feature Lifetimes -sil-verify-all -verify -verify-additional-prefix ov- -enable-sil-opaque-values %t/main.swift

// REQUIRES: swift_feature_Lifetimes

// A resilient enum from another module cannot be projected in place
// (UncheckedEnumDataAddrInstBase::isDestructive), so opaque values keeps its
// temporary and diagnoses the escape.

//--- Lib.swift
public enum Generic<T: ~Copyable>: ~Copyable {
  case a(T)
  case b
}

//--- main.swift
import Lib

extension Generic where T: ~Copyable {
  @available(SwiftStdlib 6.2, *)
  public var payloadRef: Ref<T>? {
    @_lifetime(borrow self)
    get { // expected-ov-note {{error in compiler-generated 'get'}}
          // expected-ov-note@-1 {{it depends on the lifetime of argument 'self'}}
      switch self {
      case .a(let x): return Ref(x)
      // expected-ov-error@-1 {{lifetime-dependent value escapes its scope}}
      // expected-ov-note@-2 {{this use causes the lifetime-dependent value to escape}}
      case .b: return nil
      @unknown default: return nil
      }
    }
  }
}
