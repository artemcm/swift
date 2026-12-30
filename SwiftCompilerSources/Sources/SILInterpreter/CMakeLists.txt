# This source file is part of the Swift.org open source project
#
# Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

# The SIL interpreter: a library the sil-interpreter pass in Optimizer drives.
#
# It compiles as strictly safe Swift 6, unlike the other compiler modules.
# Keep SWIFT_FLAGS and the swiftSettings of the SILInterpreter target in
# SwiftCompilerSources/Package.swift the same;
# test/SILOptimizer/interpreter/safety_audit.test checks that they are.
add_swift_compiler_module(SILInterpreter
  UNCACHED
  DEPENDS
    Basic AST SIL
  SOURCES
    Builtins.swift
    Decoder.swift
    Engine.swift
    EngineCalls.swift
    EngineDestroys.swift
    EngineDispatch.swift
    EngineMemory.swift
    EngineProgram.swift
    EngineTracing.swift
    EngineTypes.swift
    Floats.swift
    Frame.swift
    Host.swift
    Shims.swift
    Stops.swift
    Tracer.swift
    Values.swift
  SWIFT_FLAGS
    -swift-version 6
    -strict-memory-safety
    -enable-upcoming-feature NonisolatedNonsendingByDefault
    -enable-upcoming-feature ExistentialAny
    -enable-upcoming-feature MemberImportVisibility
    -enable-upcoming-feature InternalImportsByDefault
    -enable-upcoming-feature InferIsolatedConformances
    -default-isolation nonisolated
    -warnings-as-errors
  # Defined by some compilers only (it is not in DiagnosticGroups.def), so
  # passed only to a compiler that knows it; Package.swift leaves it out.
  WARNING_GROUPS_AS_ERRORS_IF_KNOWN
    OperatorCausesAllocation
)
