// RUN: %empty-directory(%t)
// RUN: %target-build-swift %S/init_accessors_lifetime_resolution.swift -Xfrontend -enable-lifetime-resolution -Xfrontend -disable-sil-opaque-values -o %t/no-ov -module-name main
// RUN: %target-codesign %t/no-ov
// RUN: %target-run %t/no-ov | %FileCheck %S/init_accessors_lifetime_resolution.swift
// RUN: %target-build-swift %S/init_accessors_lifetime_resolution.swift -Xfrontend -enable-lifetime-resolution -o %t/ov -module-name main
// RUN: %target-codesign %t/ov
// RUN: %target-run %t/ov | %FileCheck %S/init_accessors_lifetime_resolution.swift
// RUN: %target-build-swift %S/init_accessors_lifetime_resolution.swift -O -Xfrontend -enable-lifetime-resolution -o %t/ov-o -module-name main
// RUN: %target-codesign %t/ov-o
// RUN: %target-run %t/ov-o | %FileCheck %S/init_accessors_lifetime_resolution.swift

// REQUIRES: executable_test

// init_accessors_lifetime_resolution.swift under lifetime resolution, which
// replaces definite initialization and turns on opaque values by default.
//
// XFAIL: *
// Lifetime resolution doesn't yet choose between the init accessor and the
// setter for `assign_or_init`: it rejects the initializers that use
// `initializes` or a property wrapper with "'self' used before all stored
// properties are initialized", and lowers the rest as setter calls.
