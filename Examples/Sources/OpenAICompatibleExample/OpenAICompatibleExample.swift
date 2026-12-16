import ExampleSupport
import Foundation
import SwiftAgentKit
import SwiftAgentKitOpenAI

/// Demonstrates text and streaming against an OpenAI-compatible server such as Ollama or LM Studio.
///
/// Environment:
/// - `OPENAI_COMPAT_BASE_URL` (required), for example `http://127.0.0.1:11434/v1` for Ollama or
///   `http://127.0.0.1:1234/v1` for LM Studio
/// - `OPENAI_COMPAT_MODEL` (required), the model ID loaded on the server
/// - `OPENAI_COMPAT_API_KEY` (optional), sent as a bearer token when present
///
/// OpenAI-compatible servers advertise streaming text only by default. Pass
/// `OpenAICompatibleCapabilities(tools: true, structuredOutput: true)` when the server supports
/// those features.
@main
struct OpenAICompatibleExample {
    static func main() async throws {
        let baseURLString = try requiredEnvironment("OPENAI_COMPAT_BASE_URL")
        let modelID = try requiredEnvironment("OPENAI_COMPAT_MODEL")
        guard let baseURL = URL(string: baseURLString) else {
            throw ExampleError("OPENAI_COMPAT_BASE_URL is not a valid URL: \(baseURLString)")
        }
        let provider = try OpenAICompatibleProvider(
            baseURL: baseURL,
            apiKey: optionalEnvironment("OPENAI_COMPAT_API_KEY")
        )
        let model = provider.chat(modelID)
        try await runTextDemo(model: model, providerName: "OpenAI-compatible")
    }
}
