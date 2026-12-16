import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitAnthropic

@Suite("Anthropic retryability enrichment")
struct AnthropicRetryableEnrichmentTests {
    private let nonRetryable = AIError(kind: .transport, message: "Connection lost.", retryable: false)

    @Test func bufferedContextPreservesRetryableFalseAndSkipsRetry() async throws {
        let transport = MockTransport(onSend: { _ in throw self.nonRetryable })
        let runtime = AIRuntime(retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none))
        let error = await captureAIError {
            _ = try await generateText(
                model: makeModel(transport: transport),
                prompt: "Hi",
                runtime: runtime
            )
        }
        #expect(error?.kind == .transport)
        #expect(error?.isRetryable == false)
        #expect(error?.providerID == "anthropic")
        #expect(error?.modelID == "claude-sonnet-4-5")
        #expect(transport.requests.count == 1)
    }

    @Test func streamingContextPreservesRetryableFalseAndSkipsRetry() async throws {
        let transport = MockTransport(onStream: { _ in throw self.nonRetryable })
        let runtime = AIRuntime(retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none))
        let error = await captureAIError {
            for try await _ in streamText(
                model: makeModel(transport: transport),
                prompt: "Hi",
                runtime: runtime
            ) {}
        }
        #expect(error?.kind == .transport)
        #expect(error?.isRetryable == false)
        #expect(transport.requests.count == 1)
    }
}
