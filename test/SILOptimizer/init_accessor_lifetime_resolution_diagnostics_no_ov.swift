// RUN: %empty-directory(%t)
// RUN: split-file %S/init_accessor_lifetime_resolution_diagnostics.swift %t
// RUN: not %target-swift-frontend -emit-sil -module-name m -enable-lifetime-resolution -disable-sil-opaque-values %t/missing_init.swift -o /dev/null 2>&1 | %FileCheck %t/missing_init.swift

// XFAIL: *
// Without opaque values, lifetime resolution doesn't diagnose an
// `initializes` property that the init accessor body leaves uninitialized:
// the compiler aborts in the memory lifetime verifier ("indirect argument is
// not alive at function return"). `not` (without `--crash`) requires a clean
// failure with a diagnostic.
