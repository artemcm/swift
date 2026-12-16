// The function-only mandatory pipeline must stay in the legacy pipeline's
// order, and leave out only the module passes it has no on-demand form of.
// The checker reads the pass slots that actually run on both paths. A pass
// that upstream moves, adds, or removes in addMandatoryDiagnosticOptPipeline
// fails here until addFunctionOnlyMandatoryDiagnosticOptPipeline is updated to
// match.

// RUN: %empty-directory(%t)
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M %s \
// RUN:   -o /dev/null -Xllvm -sil-print-pass-name 2> %t/legacy.passes
// RUN: %target-swift-frontend -emit-sil -parse-as-library -module-name M %s \
// RUN:   -o /dev/null -Xllvm -sil-print-pass-name \
// RUN:   -Xllvm -sil-on-demand-emission 2> %t/ondemand.passes
// RUN: %{python} %S/Inputs/on_demand_pass_order_check.py \
// RUN:   %t/legacy.passes %t/ondemand.passes \
// RUN:   DiagnoseUnknownConstValues DiagnoseUnnecessaryPreconcurrencyImports \
// RUN:   Differentiation EmbeddedSwiftDiagnostics \
// RUN:   MandatoryPerformanceOptimizations OnoneSimplification \
// RUN:   PerformanceDiagnostics | %FileCheck %s

// CHECK: pass order: {{[0-9]+}} legacy slots, {{[0-9]+}} on demand, 7 omitted

// A local var captured by a closure, so that the closure group passes and
// AllocBoxToStack have work to do.
func counter(_ n: Int) -> Int {
  var total = 0
  let add = { (x: Int) in total += x }
  for i in 0..<n { add(i) }
  return total
}
