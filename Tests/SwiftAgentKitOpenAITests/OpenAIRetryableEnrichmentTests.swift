import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI retryability enrichment")
struct OpenAIRetryableEnrichmentTests {
    private let nonRetryable = AIError(kind: .transport, message: "Connection lost.", retryable: false)

    @Test func bufferedErrorEnrichmentPreservesRetryableFalseAndSkipsRetry() async throws {
        let transport = RecordingTransport(stubs: [
            .failure(nonRetryable),
            try .okFile("chat-text.json"),
        ])
        let provider = makeProvider(transport: transport)
        let runtime = AIRuntime(retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none))
        let error = await captureError {
            _ = try await generateText(
                model: provider.chat("gpt-4o-mini"),
                prompt: "Hi",
                runtime: runtime
            )
        }
        let aiError = expectAIError(error, kind: .transport)
        #expect(aiError?.isRetryable == false)
        #expect(aiError?.providerID == "openai")
        #expect(aiError?.modelID == "gpt-4o-mini")
        #expect(transport.requestCount == 1)
    }

    @Test func streamingErrorEnrichmentPreservesRetryableFalseAndSkipsRetry() async throws {
        let transport = RecordingTransport(stubs: [
            .failure(nonRetryable),
            try .sseFile("chat-text.sse"),
        ])
        let provider = makeProvider(transport: transport)
        let runtime = AIRuntime(retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none))
        let error = await captureError {
            _ = try await collectRunEvents(streamText(
                model: provider.chat("gpt-4o-mini"),
                prompt: "Hi",
                runtime: runtime
            ))
        }
        let aiError = expectAIError(error, kind: .transport)
        #expect(aiError?.isRetryable == false)
        #expect(transport.requestCount == 1)
    }
}
