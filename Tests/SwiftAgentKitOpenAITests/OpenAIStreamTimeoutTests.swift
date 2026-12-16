import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI stream timeouts")
struct OpenAIStreamTimeoutTests {
    @Test func publicStreamTextPreservesSSEIdleTimeoutWithoutRunDeadline() async throws {
        let transport = HangingStreamTransport()
        let provider = OpenAIProvider(apiKey: "test-key", transport: transport)
        let runtime = AIRuntime(retry: .none, timeout: nil, idleTimeout: .milliseconds(25))
        let error = await captureError {
            _ = try await collectRunEvents(streamText(
                model: provider.responses("gpt-4.1"),
                prompt: "Hi",
                runtime: runtime
            ))
        }
        #expect(!(error is CancellationError))
        let aiError = expectAIError(error, kind: .timeout(.stream))
        #expect(aiError?.providerID == "openai")
        #expect(aiError?.modelID == "gpt-4.1")
    }
}
