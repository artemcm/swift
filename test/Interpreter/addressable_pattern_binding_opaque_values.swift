// RUN: %target-run-simple-swift(-enable-experimental-feature AddressableParameters -enable-experimental-feature BorrowAndMutateAccessors -enable-experimental-feature BuiltinModule) | %FileCheck %s
// RUN: %target-run-simple-swift(-Xfrontend -enable-sil-opaque-values -Xfrontend -sil-verify-all -enable-experimental-feature AddressableParameters -enable-experimental-feature BorrowAndMutateAccessors -enable-experimental-feature BuiltinModule) | %FileCheck %s
// RUN: %target-run-simple-swift(-O -Xfrontend -enable-sil-opaque-values -enable-experimental-feature AddressableParameters -enable-experimental-feature BorrowAndMutateAccessors -enable-experimental-feature BuiltinModule) | %FileCheck %s

// REQUIRES: executable_test
// REQUIRES: swift_feature_AddressableParameters
// REQUIRES: swift_feature_BorrowAndMutateAccessors
// REQUIRES: swift_feature_BuiltinModule

// Verify at runtime that addressable uses of borrowed pattern bindings project
// directly from the subject's storage (matching pointer identity with the outer
// storage and evaluating borrow accessors/subscripts exactly once).

import Builtin

var borrowPropCalls = 0
var borrowSubCalls = 0

@inline(never)
func addrOf<T: ~Copyable>(_ x: borrowing @_addressable T) -> UnsafeRawPointer {
  UnsafeRawPointer(Builtin.addressOfBorrow(x))
}

@inline(never)
@_semantics("optimize.sil.specialize.generic.never")
func checkParam<T: ~Copyable>(_ o: borrowing T?) -> Bool {
  let outer = addrOf(o)
  switch o {
  case .some(let x) where addrOf(x) == outer:
    let p1 = addrOf(x)
    let p2 = addrOf(x)
    return p1 == outer && p2 == outer
  default:
    return false
  }
}

struct Box<T: ~Copyable>: ~Copyable {
  var _o: T?

  var p: T? {
    borrow {
      borrowPropCalls += 1
      return _o
    }
  }

  subscript(i: Int) -> T? {
    borrow {
      borrowSubCalls += 1
      return _o
    }
  }

  @inline(never)
  @_semantics("optimize.sil.specialize.generic.never")
  func checkField() -> Bool {
    let outer = addrOf(_o)
    switch _o {
    case .some(let x) where addrOf(x) == outer:
      let p1 = addrOf(x)
      let p2 = addrOf(x)
      return p1 == outer && p2 == outer
    default:
      return false
    }
  }

  @inline(never)
  @_semantics("optimize.sil.specialize.generic.never")
  func checkBorrowProp() -> Bool {
    let outer = addrOf(_o)
    switch p {
    case .some(let x) where addrOf(x) == outer:
      let p1 = addrOf(x)
      let p2 = addrOf(x)
      return p1 == outer && p2 == outer
    default:
      return false
    }
  }

  @inline(never)
  @_semantics("optimize.sil.specialize.generic.never")
  func checkBorrowSub() -> Bool {
    let outer = addrOf(_o)
    switch self[42] {
    case .some(let x) where addrOf(x) == outer:
      let p1 = addrOf(x)
      let p2 = addrOf(x)
      return p1 == outer && p2 == outer
    default:
      return false
    }
  }
}

struct NC: ~Copyable {
  var a = 1
  var b = 2
}

let opt: NC? = NC()
let paramOK = checkParam(opt)
let box = Box(_o: NC())
let fieldOK = box.checkField()
let propOK = box.checkBorrowProp()
let subOK = box.checkBorrowSub()

// CHECK: param=true field=true prop=true(calls=1) sub=true(calls=1)
print("param=\(paramOK) field=\(fieldOK) prop=\(propOK)(calls=\(borrowPropCalls)) sub=\(subOK)(calls=\(borrowSubCalls))")
