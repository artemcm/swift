// REQUIRES: swift_swift_parser
// RUN: %empty-directory(%t)
// RUN: %host-build-swift -swift-version 5 -emit-library -o %t/%target-library-name(StopMacros) -module-name=StopMacros %S/Inputs/stop_macros.swift -g -no-toolchain-stdlib-rpath
// RUN: %{python} %S/Inputs/stop_record.py %t/record.json %target-swift-frontend -interpret-sil -diagnostic-style llvm -interpret-sil-recent=0 -load-plugin-library %t/%target-library-name(StopMacros) %s -module-name M > %t/record.out 2>&1
// RUN: %FileCheck %s < %t/record.out
// RUN: not %target-swift-frontend -interpret-sil -interpret-sil-trace=calls -load-plugin-library %t/%target-library-name(StopMacros) %s -module-name M -interpret-sil-stop-json=%t/swift-style.json 2> %t/swift-style.err
// RUN: %FileCheck %s --check-prefix=SWIFT-STYLE < %t/swift-style.err
// RUN: %FileCheck %s --check-prefix=SWIFT-STYLE-RECORD < %t/swift-style.json

// A stop inside a macro expansion: the record names the file as the
// LLVM-style diagnostic does, the copy of the expansion's buffer that
// printing the diagnostic wrote to disk (Inputs/stop_record.py checks that a
// diagnostic line starts with the record's file, line, and column). The
// default style shows the file as `macro expansion #asAny`, at the record's
// line and column, and writes no copy, so the record names the expansion's
// buffer: whatever the trace, as with a trace of calls, which reports no
// recent events, the record is written after the diagnostic prints.

// SWIFT-STYLE: macro expansion #asAny:1:2: error: cannot interpret program: instruction not implemented: `{{.*}}init_existential_addr
// SWIFT-STYLE-RECORD: "location": {"file": "@__swiftmacro_{{[^"/]+}}.swift", "line": 1, "column": 2}

@freestanding(expression)
macro asAny<T>(_ value: T) -> Any = #externalMacro(module: "StopMacros", type: "AsAnyMacro")

// CHECK: error: cannot interpret program: instruction not implemented: `{{.*}}init_existential_addr
// CHECK: {{^}}exit status: 1{{$}}
// CHECK: instruction: "init_existential_addr"
// CHECK: location: {"file": "@__swiftmacro_{{.+}}.swift", "line": 1, "column": {{[0-9]+}}}
let value = #asAny(1)
