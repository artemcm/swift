// A closure with two scopes on demand. A @backDeployed function's body and
// its back-deployment fallback both reference the closures in the body, and
// a closure link joins both ends, so the fallback, the closure, and the body
// form one closure group (closure_group_scheduling_back_deployed.swift).
// collectClosureComponent found the closure from whichever scope ran first,
// but not the other scope, and AccessEnforcementSelection aborted with
// "function set is not closed under scope edges" (D38).

// REQUIRES: OS=macosx

// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil %s -module-name E -o %t/legacy.sil
// RUN: %target-swift-frontend -emit-sil %s -module-name E -o %t/ondemand.sil \
// RUN:   -sil-verify-all -Xllvm -sil-on-demand-emission \
// RUN:   -Xllvm -sil-print-closure-groups 2>&1 | %FileCheck %s
// RUN: diff %t/legacy.sil %t/ondemand.sil

@usableFromInline func modify(_ body: () -> ()) { body() }

// CHECK: Closure group for access-enforcement-selection: $s1E12backDeployedSiyFTwB $s1E12backDeployedSiyFyyXEfU_ $s1E12backDeployedSiyF{{$}}
@available(macOS 10.15, *)
@backDeployed(before: macOS 99)
public func backDeployed() -> Int {
  var x = 0
  modify { x += 1 }
  return x
}

// A local function captured by both scopes, which reaches the closure group
// through a closure that it captures in turn.
// CHECK: Closure group for access-enforcement-selection: {{.*}}$s1E13backDeployed2SiyF{{( |$)}}
@available(macOS 10.15, *)
@backDeployed(before: macOS 99)
public func backDeployed2() -> Int {
  var x = 0
  func bump() { modify { x += 1 } }
  bump()
  return x
}
