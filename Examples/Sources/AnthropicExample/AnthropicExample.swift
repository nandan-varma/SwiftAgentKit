import ExampleSupport
import Foundation
import SwiftAgentKit
import SwiftAgentKitAnthropic

/// Demonstrates text, streaming, tools and structured output with the Anthropic Messages API.
///
/// Environment:
/// - `ANTHROPIC_API_KEY` (required)
/// - `ANTHROPIC_MODEL` (required), for example `claude-sonnet-4-5`
@main
struct AnthropicExample {
    static func main() async throws {
        let apiKey = try requiredEnvironment("ANTHROPIC_API_KEY")
        let modelID = try requiredEnvironment("ANTHROPIC_MODEL")
        let provider = AnthropicProvider(apiKey: apiKey)
        let model = provider.model(modelID)
        try await runDemo(model: model, providerName: "Anthropic Messages")
    }
}
