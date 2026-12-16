import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI URLSession transport", .serialized)
struct OpenAIURLSessionTests {
    @Test func responsesStreamsThroughURLSessionTransport() async throws {
        FixtureURLProtocol.install(
            statusCode: 200,
            headers: ["Content-Type": "text/event-stream", "x-request-id": "req_urlproto"],
            body: try FixtureLoader.data("responses-text.sse"),
            chunkSize: 23
        )
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let provider = OpenAIProvider(apiKey: "test-key", transport: transport)
        let events = try await collectRunEvents(streamText(
            model: provider.responses("gpt-4.1"),
            prompt: "Why is the sky blue?",
            instructions: "Be concise."
        ))
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Rayleigh ", "scattering ", "favors Café ☕ blue light."])
        let result = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(result.text == "Rayleigh scattering favors Café ☕ blue light.")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(inputTokens: 18, outputTokens: 9, totalTokens: 27, cachedInputTokens: 4, reasoningTokens: 0))
        #expect(result.conversation.continuation != nil)

        let recorded = try #require(FixtureURLProtocol.requests.first)
        #expect(recorded.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(recorded.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        #expect(recorded.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(recorded.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        let bodyData = try #require(recorded.httpBody)
        let body = try JSONValue(parsing: bodyData)
        #expect(body["stream"] == .bool(true))
        #expect(body["store"] == .bool(false))
        #expect(body["model"] == .string("gpt-4.1"))
    }

    @Test func chatAndEmbeddingsThroughURLSessionTransport() async throws {
        FixtureURLProtocol.install(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: try FixtureLoader.data("chat-text.json"),
            chunkSize: 24
        )
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let provider = OpenAIProvider(apiKey: "test-key", transport: transport)
        let result = try await generateText(
            model: provider.chat("gpt-4o-mini"),
            prompt: "Say hello.",
            instructions: "Be brief."
        )
        #expect(result.text == "Hello from chat.")
        let chatRequest = try #require(FixtureURLProtocol.requests.first)
        #expect(chatRequest.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(chatRequest.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")

        FixtureURLProtocol.install(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: try FixtureLoader.data("embeddings.json"),
            chunkSize: 32
        )
        let batch = try await embedMany(
            model: provider.embedding("text-embedding-3-small", dimensions: 3),
            values: ["first", "second"]
        )
        #expect(batch.embeddings == [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]])
        let embedRequest = try #require(FixtureURLProtocol.requests.first)
        #expect(embedRequest.url?.absoluteString == "https://api.openai.com/v1/embeddings")
        #expect(embedRequest.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
        let embedBody = try JSONValue(parsing: try #require(embedRequest.httpBody))
        #expect(embedBody["model"] == .string("text-embedding-3-small"))
        #expect(embedBody["dimensions"] == .number(3))
    }

    @Test func errorStatusesThroughURLSessionTransport() async throws {
        FixtureURLProtocol.install(
            statusCode: 429,
            headers: [
                "Content-Type": "application/json",
                "retry-after": "2",
                "x-request-id": "req_urlproto_rate",
            ],
            body: try FixtureLoader.data("error-rate-limit.json"),
            chunkSize: 32
        )
        let transport = URLSessionHTTPTransport(session: stubURLSession())
        let provider = OpenAIProvider(apiKey: "test-key", transport: transport)
        let rateError = await captureError {
            _ = try await generateText(
                model: provider.responses("gpt-4.1"),
                prompt: "Hi",
                runtime: AIRuntime(retry: .none)
            )
        }
        let rateAI = expectAIError(rateError, kind: .providerStatus(429))
        #expect(rateAI?.retryAfter == .seconds(2))
        #expect(rateAI?.requestID == "req_urlproto_rate")
        #expect(rateAI?.providerID == "openai")
        #expect(rateAI?.modelID == "gpt-4.1")

        FixtureURLProtocol.install(
            statusCode: 401,
            headers: ["Content-Type": "application/json", "x-request-id": "req_urlproto_auth"],
            body: try FixtureLoader.data("error-auth.json"),
            chunkSize: 32
        )
        let authError = await captureError {
            _ = try await generateText(model: provider.chat("gpt-4o-mini"), prompt: "Hi", runtime: AIRuntime(retry: .none))
        }
        let authAI = expectAIError(authError, kind: .providerAuthentication)
        #expect(authAI?.requestID == "req_urlproto_auth")
        #expect(authAI?.message.contains("sk-secret-key") != true)
    }
}