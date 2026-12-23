// RUN: not %target-swift-frontend -interpret-sil -primary-file %s -module-name M 2>&1 | %FileCheck %s
// RUN: not %target-swift-frontend -interpret-sil -disable-diagnostic-passes %s -module-name M 2>&1 | %FileCheck %s --check-prefix=NODIAG
// RUN: not %target-swift-frontend -interpret-sil -enable-deterministic-check %s -module-name M 2>&1 | %FileCheck %s --check-prefix=DETERMINISTIC
// RUN: not %target-swift-frontend -interpret-sil -sil-debug-serialization %s -module-name M 2>&1 | %FileCheck %s --check-prefix=DEBUG-SERIALIZATION
// RUN: not %target-swift-frontend -interpret-sil -O -external-pass-pipeline-filename %t.pipeline %s -module-name M 2>&1 | %FileCheck %s --check-prefix=PIPELINE

// The interpreter runs a whole program, so -interpret-sil does not take
// primary files. It needs OSSA, which -disable-diagnostic-passes lowers
// right after SILGen, as -sil-debug-serialization's replacement for the
// mandatory pipeline does, and an external pass pipeline may (the option
// is refused before the file is read); and the deterministic check would
// run the program twice.

// CHECK: error: -interpret-sil runs the whole program and is incompatible with -primary-file
// NODIAG: error: argument '-disable-diagnostic-passes' is not allowed with '-interpret-sil'
// DETERMINISTIC: error: argument '-enable-deterministic-check' is not allowed with '-interpret-sil'
// DEBUG-SERIALIZATION: error: argument '-sil-debug-serialization' is not allowed with '-interpret-sil'
// PIPELINE: error: argument '-external-pass-pipeline-filename {{.*}}.pipeline' is not allowed with '-interpret-sil'

@_silgen_name("putchar")
func putchar(_ c: Int32) -> Int32
_ = putchar(10)
