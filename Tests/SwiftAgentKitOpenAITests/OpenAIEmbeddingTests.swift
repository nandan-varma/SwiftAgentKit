import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI embeddings")
struct OpenAIEmbeddingTests {
    @Test func mapsVectorsUsageModelAndRequest() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("embeddings.json")])
        let provider = makeProvider(transport: transport)
        let model = provider.embedding("text-embedding-3-small", dimensions: 3)

        #expect(model.identity == ModelIdentity(providerID: "openai", modelID: "text-embedding-3-small"))
        #expect(model.batchLimit == 2048)
        let batch = try await model.embed(["first", "second"])
        #expect(batch.embeddings == [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6]])
        #expect(batch.usage == TokenUsage(inputTokens: 5, totalTokens: 5))
        #expect(batch.modelID == "text-embedding-3-small")
        try expectRequestMatchesGolden(try #require(transport.requests.first), "embeddings-request.json")
    }

    @Test func embedHelpersBatchSplittingAndOrdering() async throws {
        // Single embed helper.
        let singleTransport = RecordingTransport(stubs: [try .okFile("embeddings-single.json")])
        let singleModel = makeProvider(transport: singleTransport).embedding("text-embedding-3-small")
        let single = try await embed(model: singleModel, value: "swift concurrency")
        #expect(single.embedding == [0.25, -0.5, 0.75])
        #expect(single.usage == TokenUsage(inputTokens: 2, totalTokens: 2))
        #expect(single.modelID == "text-embedding-3-small")
        let singleRequest = try #require(singleTransport.requests.first)
        let singleBody = try JSONValue(parsing: try #require(singleRequest.body))
        #expect(singleBody["input"] == .array([.string("swift concurrency")]))
        #expect(singleBody["dimensions"] == nil)

        // Out-of-order response indexes are reordered to input order.
        let orderTransport = RecordingTransport(stubs: [try .okFile("embeddings-out-of-order.json")])
        let orderModel = makeProvider(transport: orderTransport).embedding("text-embedding-3-small")
        let ordered = try await embedMany(model: orderModel, values: ["one", "two"])
        #expect(ordered.embeddings == [[1, 2, 3], [4, 5, 6]])
        #expect(ordered.usage == TokenUsage(inputTokens: 6, totalTokens: 6))

        // Values beyond batchLimit are split into multiple requests in input order.
        let splitTransport = RecordingTransport(stubs: [
            try .okFile("embeddings.json"),
            try .okFile("embeddings-single.json"),
        ])
        let splitModel = makeProvider(transport: splitTransport).embedding("text-embedding-3-small", batchLimit: 2)
        let all = try await embedMany(model: splitModel, values: ["one", "two", "three"])
        #expect(all.embeddings == [[0.1, 0.2, 0.3], [0.4, 0.5, 0.6], [0.25, -0.5, 0.75]])
        #expect(all.usage == TokenUsage(inputTokens: 7, totalTokens: 7))
        #expect(all.modelID == "text-embedding-3-small")
        #expect(splitTransport.requestCount == 2)
        let firstBody = try JSONValue(parsing: try #require(splitTransport.requests[0].body))
        let secondBody = try JSONValue(parsing: try #require(splitTransport.requests[1].body))
        #expect(firstBody["input"] == .array([.string("one"), .string("two")]))
        #expect(secondBody["input"] == .array([.string("three")]))

        // Empty input returns an empty batch without a request.
        let emptyTransport = RecordingTransport(stubs: [])
        let emptyModel = makeProvider(transport: emptyTransport).embedding("text-embedding-3-small")
        let emptyBatch = try await emptyModel.embed([])
        #expect(emptyBatch.embeddings.isEmpty)
        #expect(emptyBatch.usage == nil)
        #expect(emptyBatch.modelID == "text-embedding-3-small")
        #expect(emptyTransport.requestCount == 0)
    }

    @Test func validationRejectsBadResponsesAndLimits() async throws {
        struct Case {
            let fixture: String
            let inputs: [String]
            let messageContains: String
        }
        let cases: [Case] = [
            Case(fixture: "embeddings-duplicate-index.json", inputs: ["a", "b"], messageContains: "duplicate index"),
            Case(fixture: "embeddings-cardinality.json", inputs: ["a", "b"], messageContains: "1 vectors for 2 input values"),
            Case(fixture: "embeddings-inconsistent-dimensions.json", inputs: ["a", "b"], messageContains: "inconsistent vector dimensions"),
            Case(fixture: "embeddings-empty-vector.json", inputs: ["a"], messageContains: "empty vector"),
            Case(fixture: "embeddings-out-of-range-index.json", inputs: ["a"], messageContains: "out-of-range index"),
        ]
        for item in cases {
            let transport = RecordingTransport(stubs: [try .okFile(item.fixture)])
            let model = makeProvider(transport: transport).embedding("text-embedding-3-small")
            let error = await captureError {
                _ = try await model.embed(item.inputs)
            }
            expectAIError(error, kind: .malformedProtocol, messageContains: item.messageContains)
        }

        let inlineCases: [(body: String, messageContains: String)] = [
            ("{oops", "not valid JSON"),
            ("{}", "data array"),
            ("{\"data\":[]}", "0 vectors"),
            ("{\"data\":[{\"index\":0}]}", "embedding vector"),
            ("{\"data\":[{\"embedding\":\"base64\",\"index\":0}]}", "must be a JSON array"),
            ("{\"data\":[{\"embedding\":[0.1],\"index\":-1}]}", "out-of-range index"),
        ]
        for item in inlineCases {
            let transport = RecordingTransport(stubs: [.status(200, body: item.body)])
            let model = makeProvider(transport: transport).embedding("text-embedding-3-small")
            let error = await captureError {
                _ = try await model.embed(["a"])
            }
            expectAIError(error, kind: .malformedProtocol, messageContains: item.messageContains)
        }

        // Limits and configuration failures happen before transport.
        let transport = RecordingTransport(stubs: [])
        let provider = makeProvider(transport: transport)
        let limited = provider.embedding("text-embedding-3-small", batchLimit: 2)
        let tooMany = await captureError {
            _ = try await limited.embed(["a", "b", "c"])
        }
        expectAIError(tooMany, kind: .configuration, messageContains: "batchLimit")

        let zeroBatch = provider.embedding("text-embedding-3-small", batchLimit: 0)
        let zeroBatchError = await captureError {
            _ = try await zeroBatch.embed(["a"])
        }
        expectAIError(zeroBatchError, kind: .configuration, messageContains: "batchLimit")

        let zeroDimensions = provider.embedding("text-embedding-3-small", dimensions: 0)
        let dimensionsError = await captureError {
            _ = try await zeroDimensions.embed(["a"])
        }
        expectAIError(dimensionsError, kind: .configuration, messageContains: "dimensions")

        let emptyModelID = provider.embedding("   ")
        let modelIDError = await captureError {
            _ = try await emptyModelID.embed(["a"])
        }
        expectAIError(modelIDError, kind: .configuration, messageContains: "identifier")

        let keyless = makeProvider(transport: transport, apiKey: "")
        let keyError = await captureError {
            _ = try await keyless.embedding("text-embedding-3-small").embed(["a"])
        }
        let keyAI = expectAIError(keyError, kind: .configuration, messageContains: "API key")
        #expect(keyAI?.providerID == "openai")
        #expect(transport.requestCount == 0)
    }

    @Test func mapsUsageAndModelFallbacks() async throws {
        let transport = RecordingTransport(stubs: [
            .status(200, body: "{\"data\":[{\"index\":0,\"embedding\":[0.5]}],\"usage\":{\"prompt_tokens\":1}}"),
            .status(200, body: "{\"data\":[{\"index\":0,\"embedding\":[0.5]}]}"),
        ])
        let model = makeProvider(transport: transport).embedding("text-embedding-3-small")
        let first = try await model.embed(["a"])
        #expect(first.modelID == "text-embedding-3-small")
        #expect(first.usage == TokenUsage(inputTokens: 1))
        let second = try await model.embed(["a"])
        #expect(second.usage == nil)
        #expect(second.modelID == "text-embedding-3-small")
        #expect(second.embeddings == [[0.5]])
    }

    @Test func httpAndTransportErrorsAreTyped() async throws {
        let transport = RecordingTransport(stubs: [
            .status(
                401,
                body: try FixtureLoader.string("error-auth.json"),
                headers: HTTPHeaders(["Content-Type": "application/json", "x-request-id": "req_embed_auth"])
            ),
            .status(429, body: try FixtureLoader.string("error-quota.json")),
            .failure(URLError(.cannotConnectToHost)),
        ])
        let model = makeProvider(transport: transport).embedding("text-embedding-3-small")

        let authError = await captureError {
            _ = try await model.embed(["a"])
        }
        let authAI = expectAIError(authError, kind: .providerAuthentication, messageContains: "invalid_api_key")
        #expect(authAI?.providerID == "openai")
        #expect(authAI?.modelID == "text-embedding-3-small")
        #expect(authAI?.requestID == "req_embed_auth")
        #expect(authAI?.message.contains("sk-secret-key") != true)

        let quotaError = await captureError {
            _ = try await model.embed(["a"])
        }
        expectAIError(quotaError, kind: .providerQuota)

        let transportError = await captureError {
            _ = try await model.embed(["a"])
        }
        let transportAI = expectAIError(transportError, kind: .transport)
        #expect(transportAI?.providerID == "openai")
        #expect(transportAI?.modelID == "text-embedding-3-small")
    }

    @Test func compatibleEmbeddingsRequireExplicitCapability() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:11434/v1"))
        let defaultProvider = try OpenAICompatibleProvider(baseURL: url)
        let disabledError = await captureError {
            _ = try defaultProvider.embedding("nomic-embed-text")
        }
        expectAIError(disabledError, kind: .unsupportedCapability, messageContains: "Embeddings")

        let transport = RecordingTransport(stubs: [try .okFile("ollama-embeddings.json")])
        let provider = try OpenAICompatibleProvider(
            baseURL: url,
            capabilities: OpenAICompatibleCapabilities(embeddings: true),
            transport: transport
        )
        let model = try provider.embedding("nomic-embed-text", batchLimit: 2)
        #expect(model.identity == ModelIdentity(providerID: "openai-compatible", modelID: "nomic-embed-text"))
        let batch = try await model.embed(["local text"])
        #expect(batch.embeddings == [[0.11, 0.22, 0.33]])
        #expect(batch.usage == TokenUsage(inputTokens: 3, totalTokens: 3))
        #expect(batch.modelID == "nomic-embed-text")
        try expectRequestMatchesGolden(try #require(transport.requests.first), "compatible-embeddings-request.json")
        #expect(transport.requests.first?.headers["authorization"] == nil)

        let zeroBatchError = await captureError {
            _ = try provider.embedding("nomic-embed-text", batchLimit: 0)
        }
        expectAIError(zeroBatchError, kind: .configuration, messageContains: "batchLimit")
        let badDimensionsError = await captureError {
            _ = try provider.embedding("nomic-embed-text", dimensions: -1)
        }
        expectAIError(badDimensionsError, kind: .configuration, messageContains: "dimensions")
    }
}