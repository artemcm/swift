// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/out 2> %t/err
// RUN: %FileCheck %s < %t/out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/err

// An error thrown inside a `_modify` access makes the caller abort the
// accessor's coroutine (`abort_apply`), which resumes at its unwind block,
// runs its cleanups, and ends with `unwind`. The output is a native build's.

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

enum Stop: Error { case now }

func bump(_ v: inout Int) throws(Stop) {
  if v == 3 { throw .now }
  v += 1
}

struct Counter {
  var value: Int
  subscript(_: Int) -> Int {
    get { value }
    _modify {
      _ = putchar(77)               // M
      defer { _ = putchar(68) }     // D, when resumed and when unwound
      yield &value
      _ = putchar(82)               // R, only when resumed
    }
  }
}

var counter = Counter(value: 2)
do { try bump(&counter[0]) } catch { _ = putchar(69) }   // E
do { try bump(&counter[0]) } catch { _ = putchar(69) }
_ = putchar(Int32(48 + counter.value))
_ = putchar(10)

// CHECK:      {{^}}MRDMDE3{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT:  {{.}}
// QUIET-NOT:  {{.}}
