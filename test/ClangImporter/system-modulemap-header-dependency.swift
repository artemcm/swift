// An in-project C/ObjC header declared in a `[system]` module map outside the
// SDK and toolchain must still be recorded in emitted `.d` dependency files so
// header edits trigger Swift recompilation. Today Clang's dependency collector
// drops all `[system]` headers unless `-track-system-dependencies` is passed.
// rdar://143120274.
// XFAIL: *

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Control: without `[system]`, the header appears in the `.d` file.
// RUN: %target-swift-frontend -typecheck -I %t/normal \
// RUN:   -primary-file %t/UseNormal.swift -emit-dependencies-path %t/normal.d
// RUN: %FileCheck --check-prefix=NORMAL %s < %t/normal.d

// With `[system]` outside the SDK/toolchain, the header should still appear.
// RUN: %target-swift-frontend -typecheck -I %t/sys \
// RUN:   -primary-file %t/UseSys.swift -emit-dependencies-path %t/sys.d
// RUN: %FileCheck --check-prefix=SYS %s < %t/sys.d

// NORMAL: LocalHdr.h
// SYS: LocalHdr.h

//--- normal/LocalHdr.h
struct LocalStruct { int x; };
//--- normal/module.modulemap
module LocalNormal {
  header "LocalHdr.h"
  export *
}
//--- sys/LocalHdr.h
struct LocalSysStruct { int x; };
//--- sys/module.modulemap
module LocalSys [system] {
  header "LocalHdr.h"
  export *
}
//--- UseNormal.swift
import LocalNormal
func f(_ s: LocalStruct) -> Int32 { s.x }
//--- UseSys.swift
import LocalSys
func g(_ s: LocalSysStruct) -> Int32 { s.x }
