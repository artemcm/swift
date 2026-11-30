// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Only the call sites in main.swift are emitted; the init accessor bodies live
// in a secondary file, so this checks RawSILInstLowering of `assign_or_init`
// independently of how the bodies are lowered.

// RUN: %target-swift-frontend -emit-sil -Onone -sil-verify-all \
// RUN:   -module-name m %t/Accessors.swift -primary-file %t/main.swift \
// RUN:   -Xllvm -sil-print-after=raw-sil-inst-lowering -o /dev/null 2>&1 \
// RUN:   | %FileCheck %s --check-prefixes=CHECK,ADDR

// RUN: %target-swift-frontend -emit-sil -Onone -sil-verify-all \
// RUN:   -enable-sil-opaque-values \
// RUN:   -module-name m %t/Accessors.swift -primary-file %t/main.swift \
// RUN:   -Xllvm -sil-print-after=raw-sil-inst-lowering -o /dev/null 2>&1 \
// RUN:   | %FileCheck %s --check-prefixes=CHECK,OV

// In both modes, the `self` access is opened and every `initializes` field is
// projected, and destroyed if already initialized, before the init accessor
// is called. Under opaque values, the direct result is then stored into the
// field inside the same access.

//--- Accessors.swift
final class Token {}

struct OneAccessing {
  var scale: Int
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x, accesses: scale)
    init { _x = newValue * scale }
    get { _x }
  }
}

struct Reinit {
  var _t: Token
  var other: Int
  var t: Token {
    @storageRestrictions(initializes: _t)
    init { _t = newValue }
    get { _t }
    set { _t = newValue }
  }
}

//--- main.swift

// The `accesses` field is projected from the open `self` access.

// CHECK-LABEL: sil hidden {{.*}}@$s1m12OneAccessingV1vACSi_tcfC :
// CHECK:         [[FN:%.*]] = function_ref @$s1m12OneAccessingV1xSivi :
// CHECK-NEXT:    [[INIT:%.*]] = partial_apply [callee_guaranteed] [on_stack] [[FN]](
// CHECK-NEXT:    [[X:%.*]] = struct_element_addr [[ACCESS:%[0-9]+]], #OneAccessing._x
// CHECK-NEXT:    [[SCALE:%.*]] = struct_element_addr [[ACCESS]], #OneAccessing.scale
// ADDR-NEXT:     apply [[INIT]]([[X]], %0, [[SCALE]])
// OV-NEXT:       [[RESULT:%.*]] = apply [[INIT]](%0, [[SCALE]])
// OV-NEXT:       store [[RESULT]] to [trivial] [[X]]
// CHECK-NEXT:    end_access [[ACCESS]]
// CHECK-LABEL: } // end sil function '$s1m12OneAccessingV1vACSi_tcfC'
extension OneAccessing {
  init(v: Int) {
    self.scale = 10
    self.x = v
  }
}

// Re-initialization ([assign=0]): `_t` is already initialized but `self` is
// not, so DI picks the init accessor, and the old value must be destroyed
// before the call.

// CHECK-LABEL: sil hidden {{.*}}@$s1m6ReinitV5first6secondAcA5TokenC_AGtcfC :
// CHECK:         [[FN:%.*]] = function_ref @$s1m6ReinitV1tAA5TokenCvi :
// CHECK-NEXT:    [[INIT:%.*]] = partial_apply [callee_guaranteed] [on_stack] [[FN]](
// CHECK:         [[T:%.*]] = struct_element_addr [[ACCESS:%[0-9]+]], #Reinit._t
// CHECK-NEXT:    destroy_addr [[T]]
// ADDR-NEXT:     apply [[INIT]]([[T]], {{%.*}})
// OV-NEXT:       [[RESULT:%.*]] = apply [[INIT]]({{%.*}})
// OV-NEXT:       store [[RESULT]] to [init] [[T]]
// CHECK-NEXT:    end_access [[ACCESS]]
// CHECK-LABEL: } // end sil function '$s1m6ReinitV5first6secondAcA5TokenC_AGtcfC'
extension Reinit {
  init(first: Token, second: Token) {
    self._t = first
    self.t = second
    self.other = 0
  }
}
