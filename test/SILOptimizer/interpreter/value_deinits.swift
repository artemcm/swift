// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/none.out 2> %t/none.err
// RUN: %FileCheck %s --check-prefix=NONE < %t/none.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/none.err
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D SCOPE > %t/scope.out 2> %t/scope.err
// RUN: cat %t/scope.out %t/scope.err | %FileCheck %s --check-prefix=SCOPE
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D VALUE > %t/value.out 2> %t/value.err
// RUN: cat %t/value.out %t/value.err | %FileCheck %s --check-prefix=VALUE
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D REASSIGN > %t/reassign.out 2> %t/reassign.err
// RUN: cat %t/reassign.out %t/reassign.err | %FileCheck %s --check-prefix=REASSIGN
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D GENERIC > %t/generic.out 2> %t/generic.err
// RUN: cat %t/generic.out %t/generic.err | %FileCheck %s --check-prefix=GENERIC
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D WRAPPED > %t/wrapped.out 2> %t/wrapped.err
// RUN: cat %t/wrapped.out %t/wrapped.err | %FileCheck %s --check-prefix=WRAPPED
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D FIELD > %t/field.out 2> %t/field.err
// RUN: cat %t/field.out %t/field.err | %FileCheck %s --check-prefix=FIELD
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D CASE > %t/case.out 2> %t/case.err
// RUN: cat %t/case.out %t/case.err | %FileCheck %s --check-prefix=CASE
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M -diagnostic-style llvm -D SOME > %t/some.out 2> %t/some.err
// RUN: cat %t/some.out %t/some.err | %FileCheck %s --check-prefix=SOME

// Compiled code runs the deinit of a noncopyable struct or enum when it
// destroys the value. The interpreter does not run deinits yet, so it stops
// there, as a limitation, rather than run on without them. Destroys that run
// no deinit run on: those of a noncopyable type without one, of an Optional
// that holds nil, of an enum case without a payload, and of a generic value
// whose type is copyable. Natively (swiftc -Onone), the default run prints
// what it prints here, and each stopping case prints the same lines and then
// its deinit's letter, where the interpreter stops. (Swift cannot declare a
// deinit on a noncopyable enum yet; value_deinits.sil covers that, and the
// destroys only SIL writes.)

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func line(_ c: Int32) { _ = putchar(c); _ = putchar(10) }

struct NC: ~Copyable {
  var c: Int32
  deinit { _ = putchar(c) }
}

// Noncopyable, but destroying it runs no deinit.
struct Plain: ~Copyable {
  var n: Int32
}

// No deinit of its own; destroying it runs the deinit of its field.
struct Holder: ~Copyable {
  var nc: NC
  var n: Int32
}

enum Slot: ~Copyable {
  case empty
  case full(NC)
}

struct Wrapper<T: ~Copyable>: ~Copyable {
  var t: T
}

func consumeIt<T: ~Copyable>(_ t: consuming T) {}

func noDeinits() {
  let plain = Plain(n: 1)
  let none: NC? = nil
  let somePlain: Plain? = Plain(n: 2)
  let empty = Slot.empty
  consumeIt(Int32(3))
  consumeIt(Wrapper(t: Int32(4)))
  consumeIt(Plain(n: 5))
  line(48 + plain.n)
  _ = none
  _ = somePlain
  _ = empty
}
noDeinits()
line(79)

// NONE:      {{^}}1{{$}}
// NONE-NEXT: {{^}}O{{$}}
// NONE-NEXT: {{^}}exit status: 0{{$}}
// NONE-NOT: {{.}}
// QUIET-NOT: {{.}}

// The end of a local's scope (destroy_addr); natively, A after a.
#if SCOPE
func scopeEnd() {
  let a = NC(c: 65)
  line(a.c + 32)
}
scopeEnd()
#endif

// SCOPE:      {{^}}O{{$}}
// SCOPE-NEXT: {{^}}a{{$}}
// SCOPE-NEXT: {{^}}exit status: 1{{$}}
// SCOPE-NEXT: error: cannot interpret program: destroying NC runs its deinit, which the interpreter does not run yet
// SCOPE-NEXT: {{^}}  let a = NC(c: 65){{$}}

// A discarded result (destroy_value); natively, B.
#if VALUE
_ = NC(c: 66)
#endif

// VALUE:      {{^}}O{{$}}
// VALUE-NEXT: {{^}}exit status: 1{{$}}
// VALUE-NEXT: error: cannot interpret program: destroying NC runs its deinit, which the interpreter does not run yet
// VALUE-NEXT: {{^}}_ = NC(c: 66){{$}}

// An assignment destroys the old value first; natively, C before d.
#if REASSIGN
func reassign() {
  var v = NC(c: 67)
  v = NC(c: 68)
  line(v.c + 32)
}
reassign()
#endif

// REASSIGN:      {{^}}O{{$}}
// REASSIGN-NEXT: {{^}}exit status: 1{{$}}
// REASSIGN-NEXT: error: cannot interpret program: destroying NC runs its deinit, which the interpreter does not run yet
// REASSIGN-NEXT: {{^}}  v = NC(c: 68){{$}}

// A generic function destroys its T (destroy_addr of $*T), here NC, so the
// check is decided for the type T stands for; natively, E.
#if GENERIC
consumeIt(NC(c: 69))
#endif

// GENERIC:      {{^}}O{{$}}
// GENERIC-NEXT: {{^}}exit status: 1{{$}}
// GENERIC-NEXT: error: cannot interpret program: destroying NC runs its deinit, which the interpreter does not run yet
// GENERIC-NEXT: {{^}}func consumeIt<T: ~Copyable>(_ t: consuming T) {}{{$}}
// GENERIC:      note: in @main
// GENERIC-NEXT: {{^}}consumeIt(NC(c: 69)){{$}}

// A generic struct's field, of the type its argument stands for; natively, I.
#if WRAPPED
consumeIt(Wrapper(t: NC(c: 73)))
#endif

// WRAPPED:      {{^}}O{{$}}
// WRAPPED-NEXT: {{^}}exit status: 1{{$}}
// WRAPPED-NEXT: error: cannot interpret program: destroying Wrapper<NC> runs the deinit of NC, which the interpreter does not run yet

// A field's deinit, in a struct without one; natively, F after 1.
#if FIELD
func holder() {
  let h = Holder(nc: NC(c: 70), n: 1)
  line(48 + h.n)
}
holder()
#endif

// FIELD:      {{^}}O{{$}}
// FIELD-NEXT: {{^}}1{{$}}
// FIELD-NEXT: {{^}}exit status: 1{{$}}
// FIELD-NEXT: error: cannot interpret program: destroying Holder runs the deinit of NC, which the interpreter does not run yet

// The payload of the case the enum holds; natively, G.
#if CASE
func full() {
  let f = Slot.full(NC(c: 71))
  _ = f
}
full()
#endif

// CASE:      {{^}}O{{$}}
// CASE-NEXT: {{^}}exit status: 1{{$}}
// CASE-NEXT: error: cannot interpret program: destroying Slot runs the deinit of NC, which the interpreter does not run yet

// An Optional that holds a value; natively, H.
#if SOME
func some() {
  let s: NC? = NC(c: 72)
  _ = s
}
some()
#endif

// SOME:      {{^}}O{{$}}
// SOME-NEXT: {{^}}exit status: 1{{$}}
// SOME-NEXT: error: cannot interpret program: destroying Optional<NC> runs the deinit of NC, which the interpreter does not run yet
