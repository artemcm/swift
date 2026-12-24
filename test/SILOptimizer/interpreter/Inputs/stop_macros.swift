import SwiftSyntax
import SwiftSyntaxMacros

/// `#asAny(x)` expands to `(x as Any)`, which makes an existential the
/// interpreter does not implement yet: a stop inside a macro expansion.
public struct AsAnyMacro: ExpressionMacro {
  public static func expansion(
    of node: some FreestandingMacroExpansionSyntax,
    in context: some MacroExpansionContext
  ) -> ExprSyntax {
    guard let argument = node.arguments.first?.expression else {
      return "()"
    }
    return "(\(argument) as Any)"
  }
}
