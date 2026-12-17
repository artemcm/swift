# This source file is part of the Swift.org open source project
#
# Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
# Licensed under Apache License v2.0 with Runtime Library Exception
#
# See http://swift.org/LICENSE.txt for license information
# See http://swift.org/CONTRIBUTORS.txt for Swift project authors

# The SIL interpreter: a library the sil-interpreter pass in Optimizer drives.
# It compiles with flags of its own (strict settings; see SWIFT_FLAGS).
add_swift_compiler_module(SILInterpreter
  DEPENDS
    Basic AST SIL
  SOURCES
    Builtins.swift
    Decoder.swift
    Engine.swift
    Floats.swift
    Host.swift
    Shims.swift
    Values.swift
  SWIFT_FLAGS
)
