// RUN: %target-swift-frontend -interpret-sil %s -module-name M | od -An -tx1 | %FileCheck %s

// The program's output reaches stdout byte for byte, valid UTF-8 or not, and
// putchar returns the byte it wrote, as an unsigned char.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

let latin1 = putchar(0x1E9)   // writes 0xE9
_ = putchar(latin1 == 0xE9 ? 89 : 78)
let minusOne = putchar(-1)    // writes 0xFF
_ = putchar(minusOne == 255 ? 89 : 78)

// CHECK: e9 59 ff 59
