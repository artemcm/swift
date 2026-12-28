// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -sil-output-path %t/run.sil > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err
// RUN: %FileCheck %s --check-prefix=SIL < %t/run.sil

// A static property whose initializer is a literal gets a static
// initializer, and its addressor returns the global's address as a raw
// pointer (address_to_pointer), which each access turns back into an
// address (pointer_to_address), to read or to write. The expected lines are
// what the native -Onone program prints.

// SIL-LABEL: sil hidden [global_init] [ossa] @$s1M6ConfigO5countSivau :
// SIL: address_to_pointer
// SIL: } // end sil function '$s1M6ConfigO5countSivau'
// SIL-LABEL: sil hidden [ossa] @$s1M4bumpyyF :
// SIL: pointer_to_address {{.*}} to [strict] $*Int
// SIL: } // end sil function '$s1M4bumpyyF'

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func digits(_ n: Int) {
  if n >= 10 { digits(n / 10) }
  _ = putchar(Int32(48 + n % 10))
}

enum Config {
  static var count: Int = 3
  static var on: Bool = false
  static let limit: Int? = 40
}

func bump() {
  Config.count += 10
  Config.on.toggle()
}

// CHECK: {{^}}3{{$}}
// CHECK-NEXT: {{^}}13 Y{{$}}
// CHECK-NEXT: {{^}}40{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
digits(Config.count)
_ = putchar(10)
bump()
digits(Config.count)
_ = putchar(32)
_ = putchar(Config.on ? 89 : 78)
_ = putchar(10)
digits(Config.limit ?? 0)
_ = putchar(10)
