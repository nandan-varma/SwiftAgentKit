import ExampleSupport
import Foundation
import SwiftAgentKit
import SwiftAgentKitOpenAI

/// Demonstrates text, streaming, tools and structured output with the OpenAI Responses API.
///
/// Environment:
/// - `OPENAI_API_KEY` (required)
/// - `OPENAI_MODEL` (required), for example `gpt-4.1`
@main
struct OpenAIExample {
    static func main() async throws {
        let apiKey = try requiredEnvironment("OPENAI_API_KEY")
        let modelID = try requiredEnvironment("OPENAI_MODEL")
        let provider = OpenAIProvider(apiKey: apiKey)
        let model = provider.responses(modelID)
        try await runDemo(model: model, providerName: "OpenAI Responses")
    }
}
