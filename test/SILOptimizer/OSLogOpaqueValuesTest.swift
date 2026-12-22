//===--- OSLogOpaqueValuesTest.swift --------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

// RUN: %target-swift-frontend -enable-sil-opaque-values -emit-sil -primary-file %s -Xllvm -sil-print-after=OSLogOptimization -o /dev/null 2>&1 | %FileCheck %s
// RUN: %target-swift-frontend -enable-sil-opaque-values -O -emit-sil -primary-file %s -o /dev/null -verify
//
// REQUIRES: VENDOR=apple

// End-to-end tests that OSLogOptimization succeeds under
// -enable-sil-opaque-values when AddressLowering hoists alloc_stacks for
// resilient options (@out indirect results and inject_enum_addr) before the
// start of the interpolation.

import OSLogTestHelper

// CHECK-LABEL: @${{.*}}testOpaqueValuesPrivacyAndDefaultArgs
func testOpaqueValuesPrivacyAndDefaultArgs(_ s: String, _ cond: Bool) {
  // Hoisted @out alloc_stack for OSLogPrivacy.public and default alignment.
  // CHECK: string_literal oslog "hi %{public}s"
  _osLogTestHelper("hi \(s, privacy: .public)")

  if cond {
    // Hoisted @out alloc_stacks for default alignment and default privacy.
    // CHECK: string_literal oslog "hi %s"
    _osLogTestHelper("hi \(s)")
  }

  // Hoisted alloc_stack for resilient OSLogPrivacy.Mask initialized via
  // inject_enum_addr.
  // CHECK: string_literal oslog "masked %{private,mask.hash}s"
  _osLogTestHelper("masked \(s, privacy: .private(mask: .hash))")

  // CHECK: string_literal oslog "auto-masked %{mask.hash}s"
  _osLogTestHelper("auto-masked \(s, privacy: .auto(mask: .hash))")

  // CHECK: string_literal oslog "unmasked %s"
  _osLogTestHelper("unmasked \(s, privacy: .auto(mask: .none))")
}

// CHECK-LABEL: @${{.*}}testOpaqueValuesFormattingAndAlignment
func testOpaqueValuesFormattingAndAlignment(_ s: String, _ u: UInt, _ d: Double, _ cols: Int) {
  // CHECK: string_literal oslog "aligned %{public}-*s"
  _osLogTestHelper("aligned \(s, align: .left(columns: cols), privacy: .public)")

  // CHECK: string_literal oslog "hex 0x%.*lX"
  _osLogTestHelper("hex \(u, format: .hex(includePrefix: true, uppercase: true, minDigits: 4))")

  // CHECK: string_literal oslog "float %+.*f"
  _osLogTestHelper("float \(d, format: .fixed(precision: 2, explicitPositiveSign: true))")
}
