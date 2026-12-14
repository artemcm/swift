// Boundary guards for Photos Stage 1 (rdar://183343273): while explicitly typed
// `private`/`fileprivate` global initializers should eventually stop altering
// the interface hash, an *inferred* `private` global (whose initializer
// determines its type) and a `public` global initializer must continue to alter
// the interface hash.

// RUN: %empty-directory(%t)
// RUN: split-file %s %t

// Inferred private global: changing initializer changes the inferred type.
// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -primary-file %t/inferred-a.swift 2> %t/inferred-a.hash
// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -primary-file %t/inferred-b.swift 2> %t/inferred-b.hash
// RUN: not cmp %t/inferred-a.hash %t/inferred-b.hash

// Explicit public global: changing initializer must still change the hash.
// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -primary-file %t/public-a.swift 2> %t/public-a.hash
// RUN: %target-swift-frontend -dump-interface-hash \
// RUN:   -primary-file %t/public-b.swift 2> %t/public-b.hash
// RUN: not cmp %t/public-a.hash %t/public-b.hash

//--- inferred-a.swift
private let inferredFlag = { Int(1) }()
//--- inferred-b.swift
private let inferredFlag = { Int8(1) }()
//--- public-a.swift
public let publicFlag: Bool = { true }()
//--- public-b.swift
public let publicFlag: Bool = { false }()
