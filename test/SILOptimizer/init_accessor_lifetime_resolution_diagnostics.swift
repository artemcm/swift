// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Without lifetime resolution (definite initialization): the baseline.
// RUN: not %target-swift-frontend -emit-sil -module-name m %t/missing_init.swift -o /dev/null 2>&1 | %FileCheck %t/missing_init.swift
// RUN: not %target-swift-frontend -emit-sil -module-name m %t/access_before_init.swift -o /dev/null 2>&1 | %FileCheck %t/access_before_init.swift

// Lifetime resolution must diagnose the same mistakes, without and with
// opaque values. The wording may differ from definite initialization's, so
// the CHECK lines only require an error at the right place that names the
// property.
//
// These RUN lines are expected to fail. Today, without opaque values,
// lifetime resolution does not diagnose an `initializes` property that the
// init accessor body leaves uninitialized: the compiler aborts in the memory
// lifetime verifier ("indirect argument is not alive at function return").
// With opaque values, SILGen of the init accessor bodies crashes first.
// `not` (without `--crash`) requires a clean failure with a diagnostic.
// RUN: not %target-swift-frontend -emit-sil -module-name m -enable-lifetime-resolution -disable-sil-opaque-values %t/missing_init.swift -o /dev/null 2>&1 | %FileCheck %t/missing_init.swift
// RUN: not %target-swift-frontend -emit-sil -module-name m -enable-lifetime-resolution -disable-sil-opaque-values %t/access_before_init.swift -o /dev/null 2>&1 | %FileCheck %t/access_before_init.swift
// RUN: not %target-swift-frontend -emit-sil -module-name m -enable-lifetime-resolution %t/missing_init.swift -o /dev/null 2>&1 | %FileCheck %t/missing_init.swift
// RUN: not %target-swift-frontend -emit-sil -module-name m -enable-lifetime-resolution %t/access_before_init.swift -o /dev/null 2>&1 | %FileCheck %t/access_before_init.swift

//--- missing_init.swift

struct MissingInit {
  var _x: Int
  var _y: Int
  var xy: Int {
    @storageRestrictions(initializes: _x, _y)
    init {
      _x = newValue
    }
    get { _x }
  }
}

// CHECK: missing_init.swift:{{[0-9]+}}:{{[0-9]+}}: error: {{.*}}'_y'
// CHECK-NOT: memory lifetime failure

//--- access_before_init.swift

struct AccessBeforeInit {
  var scale: Int
  var _x: Int
  var x: Int {
    @storageRestrictions(initializes: _x, accesses: scale)
    init { _x = newValue * scale }
    get { _x }
  }
  init(v: Int) {
    self.x = v // The init accessor reads `scale`, which is not initialized yet.
    self.scale = 1
  }
}

// CHECK: access_before_init.swift:11:{{[0-9]+}}: error:
