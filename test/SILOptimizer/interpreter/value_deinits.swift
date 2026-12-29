// RUN: %empty-directory(%t)
// RUN: %{python} %S/Inputs/exit_status.py %target-swift-frontend -interpret-sil %s -module-name M > %t/run.out 2> %t/run.err
// RUN: %FileCheck %s < %t/run.out
// RUN: %FileCheck %s --check-prefix=QUIET --allow-empty < %t/run.err

// Compiled code runs the deinit of a noncopyable struct or enum when it
// destroys the value, and so does the interpreter: a deinit runs where the
// destroy is, then its body destroys the type's fields; a type without a
// deinit destroys its fields in order, or the payload of the case it holds.
// The destroys: a local's scope ending (destroy_addr), a discarded result
// (destroy_value), an assignment, which destroys the old value, a generic
// function's T (the type T stands for), a generic struct's field, a field
// of a struct without a deinit, an enum's payload, an Optional that holds
// a value, and a generic type's own deinit, which takes `self` indirectly
// and then destroys its field. Destroys that run no deinit run on: those of
// a noncopyable type without one, of an Optional that holds nil, of an enum
// case without a payload, and of a generic value whose type is copyable.
// Expected output from native `swiftc -Onone`. (Swift cannot declare a
// deinit on a noncopyable enum yet; value_deinits.sil covers that, and the
// destroys only SIL writes.)

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32

func line(_ c: Int32) { _ = putchar(c); _ = putchar(10) }

struct NC: ~Copyable {
  var c: Int32
  deinit { line(c) }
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

// Its deinit runs, and then its field's.
struct Box<T: ~Copyable>: ~Copyable {
  var t: T
  var tag: Int32
  deinit { line(tag) }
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

func scopeEnd() {
  let a = NC(c: 65)
  line(a.c + 32)
}

func discarded() {
  _ = NC(c: 66)
}

func reassign() {
  var v = NC(c: 67)
  v = NC(c: 68)
  line(v.c + 32)
}

func holder() {
  let h = Holder(nc: NC(c: 70), n: 2)
  line(48 + h.n)
}

func full() {
  let f = Slot.full(NC(c: 71))
  _ = f
}

func some() {
  let s: NC? = NC(c: 72)
  _ = s
}

func boxed() {
  let b = Box(t: NC(c: 75), tag: 74)
  line(b.tag + 32)
}

noDeinits()
line(79)
scopeEnd()
discarded()
reassign()
consumeIt(NC(c: 69))
holder()
full()
some()
consumeIt(Wrapper(t: NC(c: 73)))
boxed()
consumeIt(Box(t: Wrapper(t: NC(c: 77)), tag: 76))
line(90)

// CHECK-NOT:  {{.}}
// CHECK:      {{^}}1{{$}}
// CHECK-NEXT: {{^}}O{{$}}
// CHECK-NEXT: {{^}}a{{$}}
// CHECK-NEXT: {{^}}A{{$}}
// CHECK-NEXT: {{^}}B{{$}}
// CHECK-NEXT: {{^}}C{{$}}
// CHECK-NEXT: {{^}}d{{$}}
// CHECK-NEXT: {{^}}D{{$}}
// CHECK-NEXT: {{^}}E{{$}}
// CHECK-NEXT: {{^}}2{{$}}
// CHECK-NEXT: {{^}}F{{$}}
// CHECK-NEXT: {{^}}G{{$}}
// CHECK-NEXT: {{^}}H{{$}}
// CHECK-NEXT: {{^}}I{{$}}
// CHECK-NEXT: {{^}}j{{$}}
// CHECK-NEXT: {{^}}J{{$}}
// CHECK-NEXT: {{^}}K{{$}}
// CHECK-NEXT: {{^}}L{{$}}
// CHECK-NEXT: {{^}}M{{$}}
// CHECK-NEXT: {{^}}Z{{$}}
// CHECK-NEXT: {{^}}exit status: 0{{$}}
// CHECK-NOT: {{.}}
// QUIET-NOT: {{.}}
