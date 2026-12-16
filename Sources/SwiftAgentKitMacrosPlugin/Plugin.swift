import SwiftCompilerPlugin
import SwiftSyntaxMacros

@main
struct SwiftAgentKitMacrosPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [
        SchemaMacro.self
    ]
}