import ExampleSupport
import Foundation
import SwiftAgentKit
import SwiftAgentKitApple

/// Demonstrates text, streaming, tools and structured output with Apple Foundation Models.
///
/// Requirements: macOS 26 or later with an available Apple Intelligence model. No API key is
/// needed; tools are passed to `ToolLoopAgent` exactly like any other provider and bridged to
/// Foundation Models' native tool calling under the hood.
@main
struct AppleExample {
    static func main() async throws {
        guard #available(macOS 26.0, *) else {
            throw ExampleError("Apple Foundation Models requires macOS 26 or later.")
        }
        let provider = AppleFoundationModelsProvider()
        let model = try provider.onDevice()
        try await runDemo(
            model: model,
            providerName: "Apple Foundation Models"
        )
    }
}
