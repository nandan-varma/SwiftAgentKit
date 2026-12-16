import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxMacros

/// The compiler plugin implementation of the `@Schema` attached extension macro.
///
/// Validates the attached declaration, derives its `Schema` expression and emits an
/// extension that conforms the type to `AISchemaRepresentable` and provides `aiSchema`.
public struct SchemaMacro: ExtensionMacro {
    /// Expands `@Schema` into an `AISchemaRepresentable` extension or a diagnostic.
    ///
    /// - Parameters:
    ///   - node: The `@Schema` attribute syntax.
    ///   - declaration: The attached struct or enum declaration.
    ///   - type: The type to extend, including any enclosing type qualifiers.
    ///   - protocols: Protocols the extension macro may add conformances to.
    ///   - context: The macro expansion context used to emit diagnostics.
    /// - Returns: The generated extension, or an empty array after diagnosing an unsupported declaration.
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [ExtensionDeclSyntax] {
        do {
            let generator = SchemaMacroGenerator(
                attribute: node,
                declaration: declaration,
                type: TypeSyntax(type)
            )
            return try generator.generate()
        } catch let error as SchemaMacroError {
            context.diagnose(
                Diagnostic(node: error.node, message: SchemaMacroDiagnostic(message: error.message))
            )
            return []
        }
    }
}
