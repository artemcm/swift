// swift-tools-version:6.2
//===--- Package.swift.in - SwiftCompiler SwiftPM package -----------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2021 - 2022 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

// To successfully build, you'll need to create a couple of symlinks to an
// existing Ninja build:
//
// ln -s <project-root>/build/<Ninja-Build>/llvm-<os+arch> <project-root>/build/Default/llvm
// ln -s <project-root>/build/<Ninja-Build>/swift-<os+arch> <project-root>/build/Default/swift
//
// where <project-root> is the parent directory of the swift repository.
//
// FIXME: We may want to consider generating Package.swift as a part of the
// build.

import PackageDescription

private extension Target {
  static func compilerModuleTarget(
    name: String,
    dependencies: [Dependency],
    path: String? = nil,
    sources: [String]? = nil,
    swiftSettings: [SwiftSetting] = [.swiftLanguageMode(.v5)]) -> Target {
      .target(
        name: name,
        dependencies: dependencies,
        path: path ?? "Sources/\(name)",
        exclude: ["CMakeLists.txt"],
        sources: sources,
        swiftSettings: [
          .interoperabilityMode(.Cxx),
          .unsafeFlags([
            "-static",
            "-Xcc", "-DCOMPILED_WITH_SWIFT", "-Xcc", "-DPURE_BRIDGING_MODE",
            "-Xcc", "-UIBOutlet", "-Xcc", "-UIBAction", "-Xcc", "-UIBInspectable",
            "-Xcc", "-I../include",
            "-Xcc", "-I../../llvm-project/llvm/include",
            "-Xcc", "-I../../llvm-project/clang/include",
            "-Xcc", "-I../../build/Default/swift/include",
            "-Xcc", "-I../../build/Default/llvm/include",
            "-Xcc", "-I../../build/Default/llvm/tools/clang/include",
            "-cross-module-optimization",
          ]),
        ] + swiftSettings)
    }
}

/// The SIL interpreter compiles as strictly safe Swift 6, unlike the other
/// compiler modules. (These settings need tools version 6.2, which is also
/// the oldest host Swift the CMake build accepts.) Keep these and SWIFT_FLAGS in
/// Sources/SILInterpreter/CMakeLists.txt the same;
/// test/SILOptimizer/interpreter/safety_audit.test checks that they are.
let silInterpreterSettings: [SwiftSetting] = [
  .swiftLanguageMode(.v6),
  .strictMemorySafety(),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .defaultIsolation(nil),
  .treatAllWarnings(as: .error),
  // CMake also passes `-Werror OperatorCausesAllocation` when the compiler
  // defines that group. Not every compiler does, and with warnings as errors
  // an unknown group fails the build, so the package leaves it out.
]

let package = Package(
  name: "SwiftCompilerSources",
  platforms: [
    .macOS(.v13),
  ],
  products: [
    .library(
      name: "swiftCompilerModules",
      type: .static,
      targets: ["Basic", "AST", "SIL", "SILInterpreter", "Optimizer"]),
  ],
  dependencies: [
  ],
  // Note that targets and their dependencies must align with
  // 'SwiftCompilerSources/Sources/CMakeLists.txt'
  targets: [
    .compilerModuleTarget(
      name: "Basic",
      dependencies: []),
    .compilerModuleTarget(
      name: "AST",
      dependencies: ["Basic"]),
    .compilerModuleTarget(
      name: "SIL",
      dependencies: ["Basic", "AST"]),
    .compilerModuleTarget(
      name: "SILInterpreter",
      dependencies: ["Basic", "AST", "SIL"],
      swiftSettings: silInterpreterSettings),
    .compilerModuleTarget(
      name: "Optimizer",
      dependencies: ["Basic", "AST", "SIL", "SILInterpreter"]),
  ],
  cxxLanguageStandard: .cxx17
)
