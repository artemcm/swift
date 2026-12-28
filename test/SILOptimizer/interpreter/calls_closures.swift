// RUN: %target-swift-frontend -interpret-sil %s -module-name M | %FileCheck %s

// Function conversions: a non-throwing function passed where a throwing
// closure is expected (convert_function to an `@error any Error` type, then
// convert_escape_to_noescape, called by try_apply, which returns
// normally), and a @Sendable closure passed as a plain one (convert_function
// that drops @Sendable). Expected output from native `swiftc -Onone`.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func twice(_ x: Int32) -> Int32 { x * 2 }

func callThrowing(_ f: (Int32) throws -> Int32, _ x: Int32) -> Int32 {
  do { return try f(x) } catch { return 0 }
}

func callAny(_ f: @escaping (Int32) -> Int32, _ x: Int32) -> Int32 { f(x) }

_ = putchar(callThrowing(twice, 33))     // B
let s: @Sendable (Int32) -> Int32 = { $0 + 1 }
_ = putchar(callAny(s, 66))               // C
_ = putchar(10)

// CHECK: {{^}}BC{{$}}
