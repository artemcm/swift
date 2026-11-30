// RUN: %target-swift-emit-sil -sil-verify-all -module-name main %s | %FileCheck %s --check-prefixes=CHECK,CHECK-FRAGILE
// RUN: %target-swift-emit-sil -sil-verify-all -module-name main -enable-library-evolution %s | %FileCheck %s --check-prefixes=CHECK,CHECK-RESILIENT
// RUN: %target-swift-emit-sil -sil-verify-all -module-name main -enable-sil-opaque-values %s | %FileCheck %s --check-prefixes=CHECK,CHECK-FRAGILE
// RUN: %target-swift-emit-sil -sil-verify-all -module-name main -enable-library-evolution -enable-sil-opaque-values %s | %FileCheck %s --check-prefixes=CHECK,CHECK-RESILIENT
// RUN: %target-swift-frontend -emit-sil -O -sil-verify-all -module-name main -enable-sil-opaque-values %s -o /dev/null

// Implicit memberwise initializers that apply init accessors directly
// (`emitApplyOfInitAccessor`), without going through `assign_or_init`.
//
// The CHECK lines only pin the memberwise initializer's ABI and the call to
// each init accessor. They hold with and without opaque values.
//
// The opaque values RUN lines are expected to fail. Today SILGen of the init
// accessor bodies in this file crashes first. Once that is fixed, the
// memberwise initializer still passes field addresses as `@out` arguments
// to callees whose results are direct under opaque values.

public struct R {}

struct One {
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x)
    init { _x = newValue }
    get { _x }
  }
}

struct WithAccesses {
  var scale: Int
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x, accesses: scale)
    init { _x = newValue * scale }
    get { _x / scale }
  }
}

struct Two {
  var _a: Int
  var _b: String
  var both: (Int, String) {
    @storageRestrictions(initializes: _a, _b)
    init { (_a, _b) = newValue }
    get { (_a, _b) }
  }
}

struct Generic<T> {
  var _value: T
  var value: T {
    @storageRestrictions(initializes: _value)
    init { _value = newValue }
    get { _value }
  }
}

struct AccessesOnly {
  var x: Int
  var p: Int {
    @storageRestrictions(accesses: x)
    init { x = newValue }
    get { x }
  }
}

struct Defaulted {
  var _d: Int
  var d: Int = 7 {
    @storageRestrictions(initializes: _d)
    init { _d = newValue }
    get { _d }
  }
}

// `newValue` and the result are indirect under library evolution.
struct Resilient {
  var _y: R?
  var y: R? {
    @storageRestrictions(initializes: _y)
    init { _y = newValue }
    get { _y }
  }
}

_ = One.init
_ = WithAccesses.init
_ = Two.init
_ = Generic<String>.init
_ = AccessesOnly.init
_ = Defaulted.init(d:)
_ = Resilient.init(y:)

// CHECK-LABEL: sil hidden {{.*}}@$s4main3OneV1xACSi_tcfC : $@convention(method) (Int, @thin One.Type) -> One {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main3OneV1xSivi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-LABEL: sil hidden {{.*}}@$s4main12WithAccessesV5scale1xACSi_SitcfC : $@convention(method) (Int, Int, @thin WithAccesses.Type) -> WithAccesses {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main12WithAccessesV1xSivi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-LABEL: sil hidden {{.*}}@$s4main3TwoV4bothACSi_SSt_tcfC : $@convention(method) (Int, @owned String, @thin Two.Type) -> @owned Two {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main3TwoV4bothSi_SStvi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-LABEL: sil hidden {{.*}}@$s4main7GenericV5valueACyxGx_tcfC : $@convention(method) <T> (@in T, @thin Generic<T>.Type) -> @out Generic<T> {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main7GenericV5valuexvi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-LABEL: sil hidden {{.*}}@$s4main12AccessesOnlyV1x1pACSi_SitcfC : $@convention(method) (Int, Int, @thin AccessesOnly.Type) -> AccessesOnly {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main12AccessesOnlyV1pSivi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-LABEL: sil hidden {{.*}}@$s4main9DefaultedV1dACSi_tcfC : $@convention(method) (Int, @thin Defaulted.Type) -> Defaulted {
// CHECK:         [[INIT:%.*]] = function_ref @$s4main9DefaultedV1dSivi :
// CHECK:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-FRAGILE-LABEL: sil hidden {{.*}}@$s4main9ResilientV1yAcA1RVSg_tcfC : $@convention(method) (Optional<R>, @thin Resilient.Type) -> Resilient {
// CHECK-FRAGILE:         [[INIT:%.*]] = function_ref @$s4main9ResilientV1yAA1RVSgvi :
// CHECK-FRAGILE:         apply [[INIT]]{{(<.*>)?}}(
// CHECK-RESILIENT-LABEL: sil hidden {{.*}}@$s4main9ResilientV1yAcA1RVSg_tcfC : $@convention(method) (@in Optional<R>, @thin Resilient.Type) -> @out Resilient {
// CHECK-RESILIENT:         [[INIT:%.*]] = function_ref @$s4main9ResilientV1yAA1RVSgvi :
// CHECK-RESILIENT:         apply [[INIT]]{{(<.*>)?}}(
