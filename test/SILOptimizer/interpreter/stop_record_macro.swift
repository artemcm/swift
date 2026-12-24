// REQUIRES: swift_swift_parser
// RUN: %empty-directory(%t)
// RUN: %host-build-swift -swift-version 5 -emit-library -o %t/%target-library-name(StopMacros) -module-name=StopMacros %S/Inputs/stop_macros.swift -g -no-toolchain-stdlib-rpath
// RUN: %{python} %S/Inputs/stop_record.py %t/record.json %target-swift-frontend -interpret-sil -diagnostic-style llvm -interpret-sil-recent=0 -load-plugin-library %t/%target-library-name(StopMacros) %s -module-name M > %t/record.out 2>&1
// RUN: %FileCheck %s < %t/record.out

// A stop inside a macro expansion: the record names the file as the
// diagnostic does, the copy of the expansion's buffer that printing the
// diagnostic wrote to disk (Inputs/stop_record.py checks that a diagnostic
// line starts with the record's file, line, and column).

@freestanding(expression)
macro asAny<T>(_ value: T) -> Any = #externalMacro(module: "StopMacros", type: "AsAnyMacro")

// CHECK: error: cannot interpret program: instruction not implemented: `{{.*}}init_existential_addr
// CHECK: exit status: 1
// CHECK: instruction: "init_existential_addr"
// CHECK: location: {"file": "@__swiftmacro_{{.+}}.swift", "line": 1, "column": {{[0-9]+}}}
let value = #asAny(1)
