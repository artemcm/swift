// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s
// REQUIRES: OS=macosx

// `if #available` checks the deployment target can't fold are answered for
// the deployment target, the oldest OS the program can run on. For an
// unreleased version (9999) that is false, as a native run on macOS 27.4
// answers too, though the standard library's source can answer true.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

if #available(macOS 9999, *) {
  _ = putchar(89)
} else {
  _ = putchar(78)
}
if #available(macOS 99, *) {
  _ = putchar(89)
} else {
  _ = putchar(78)
}
_ = putchar(10)

// CHECK: NN
