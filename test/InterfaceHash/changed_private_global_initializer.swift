// The file's interface hash excludes the initializer tokens of a top-level
// `private` global with an explicit non-opaque type, so changing the closure
// body leaves the file's interface hash unchanged and avoids cross-module
// rebuild cascades (Photos Stage 1).
// rdar://183343273.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t
// RUN: %target-swift-frontend -dump-interface-hash -primary-file %t/a.swift 2> %t/a.hash
// RUN: %target-swift-frontend -dump-interface-hash -primary-file %t/b.swift 2> %t/b.hash
// RUN: cmp %t/a.hash %t/b.hash

//--- a.swift
private let flag: Bool = { true }()

//--- b.swift
private let flag: Bool = { false }()
