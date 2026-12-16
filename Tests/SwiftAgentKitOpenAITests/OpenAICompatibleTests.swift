import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI-compatible providers")
struct OpenAICompatibleTests {
    private let recipeSchema: Schema = .object([
        "title": .required(.string(minLength: 1, maxLength: 80)),
        "ingredients": .required(.array(of: .string(), minItems: 1)),
        "notes": .optional(.string()),
        "difficulty": .optional(.string(allowed: ["easy", "medium", "hard"])),
    ])

    private func recipeOutput() -> Output.Object<Recipe> {
        Output.object(Recipe.self, name: "recipe", schema: recipeSchema)
    }

    private func url(_ string: String) throws -> URL {
        try #require(URL(string: string))
    }

    @Test func defaultsUseOllamaFixturesAndStreamWithoutUsageOrAuth() async throws {
        let transport = RecordingTransport(stubs: [
            try .okFile("ollama-chat.json"),
            try .sseFile("ollama-chat.sse", chunkSize: 15),
        ])
        let provider = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434/v1"), transport: transport)
        let model = provider.chat("llama3.2")
        #expect(model.identity == ModelIdentity(providerID: "openai-compatible", modelID: "llama3.2"))
        #expect(model.capabilities == ModelCapabilities(streaming: true, tools: false, structuredOutput: false))

        let result = try await generateText(model: model, prompt: "Hello")
        #expect(result.text == "Local answer.")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(inputTokens: 16, outputTokens: 3, totalTokens: 19))
        let request = try #require(transport.requests.first)
        try expectRequestMatchesGolden(request, "compatible-ollama-chat-request.json")
        #expect(request.headers["authorization"] == nil)

        // A trailing slash on the base URL is normalized and the endpoint is appended once.
        let streamProvider = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434/v1/"), transport: transport)
        let events = try await collectRunEvents(streamText(model: streamProvider.chat("llama3.2"), prompt: "Hello"))
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Local ", "answer."])
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(finish.text == "Local answer.")
        #expect(finish.finishReason == .stop)
        #expect(finish.usage == TokenUsage())
        try expectRequestMatchesGolden(try #require(transport.requests.dropFirst().first), "compatible-ollama-stream-request.json")
    }

    @Test func defaultCapabilitiesRejectToolsStructuredOutputAndEmbeddings() async throws {
        let transport = RecordingTransport(stubs: [])
        let provider = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434/v1"), transport: transport)

        let toolError = await captureError {
            _ = try await generateText(model: provider.chat("llama3.2"), prompt: "Hi", tools: [TestTools.lookupAirport()])
        }
        expectAIError(toolError, kind: .unsupportedCapability, messageContains: "tools")

        let structuredError = await captureError {
            _ = try await generateText(model: provider.chat("llama3.2"), prompt: "Hi", output: recipeOutput())
        }
        expectAIError(structuredError, kind: .unsupportedCapability, messageContains: "structured output")

        // Direct model calls also fail before transport.
        let directModel = provider.chat("llama3.2")
        let directTools = await captureError {
            _ = try await directModel.generate(ModelRequest(messages: [.user("Hi")], tools: [ToolDescriptor(name: "t", description: "", schema: TestTools.airportSchema())]))
        }
        expectAIError(directTools, kind: .unsupportedCapability, messageContains: "tools")

        let embeddingError = await captureError {
            _ = try provider.embedding("nomic-embed-text")
        }
        expectAIError(embeddingError, kind: .unsupportedCapability, messageContains: "Embeddings")
        #expect(transport.requestCount == 0)
    }

    @Test func initializationValidatesURLsKeysAndHeaders() async throws {
        // Loopback cleartext and HTTPS are allowed.
        _ = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434/v1"))
        _ = try OpenAICompatibleProvider(baseURL: try url("http://localhost:1234/v1"))
        _ = try OpenAICompatibleProvider(baseURL: try url("http://[::1]:11434/v1"))
        _ = try OpenAICompatibleProvider(baseURL: try url("https://example.com/v1"))
        _ = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434"))

        let rejectedURLs = [
            "http://example.com/v1",
            "http://10.0.0.5:8000/v1",
            "https://example.com/v1/chat/completions",
            "https://example.com/v1/responses",
            "https://example.com/v1/embeddings",
            "https://example.com/v1?x=1",
            "https://example.com/v1#frag",
            "https://user:pass@example.com/v1",
            "ftp://example.com/v1",
        ]
        for raw in rejectedURLs {
            let error = await captureError {
                _ = try OpenAICompatibleProvider(baseURL: try url(raw))
            }
            expectAIError(error, kind: .configuration)
        }

        // Explicit opt-in allows trusted non-loopback cleartext hosts.
        let transport = RecordingTransport(stubs: [try .okFile("ollama-chat.json")])
        let trusted = try OpenAICompatibleProvider(
            baseURL: try url("http://192.168.1.20:11434/v1"),
            allowsCleartextHTTP: true,
            transport: transport
        )
        _ = try await generateText(model: trusted.chat("llama3.2"), prompt: "Hello")
        #expect(transport.requests.first?.url.absoluteString == "http://192.168.1.20:11434/v1/chat/completions")

        // Invalid API keys fail eagerly.
        for badKey in ["", "   ", "line\nbreak", "carriage\rreturn"] {
            let error = await captureError {
                _ = try OpenAICompatibleProvider(baseURL: try url("http://127.0.0.1:11434/v1"), apiKey: badKey)
            }
            expectAIError(error, kind: .configuration)
        }

        let headerError = await captureError {
            _ = try OpenAICompatibleProvider(
                baseURL: try url("https://example.com/v1"),
                headers: HTTPHeaders(["X-Bad": "line\nbreak"])
            )
        }
        expectAIError(headerError, kind: .configuration, messageContains: "header")

        // API key, custom headers and path prefix are applied to requests.
        let headerTransport = RecordingTransport(stubs: [
            try .okFile("ollama-chat.json"),
            try .okFile("ollama-chat.json"),
        ])
        let keyed = try OpenAICompatibleProvider(
            baseURL: try url("https://gateway.example.com/proxy/v1"),
            apiKey: "local-secret",
            headers: HTTPHeaders(["X-Proxy-Token": "proxy-token", "Authorization": "Custom ignored"]),
            transport: headerTransport
        )
        _ = try await generateText(model: keyed.chat("llama3.2"), prompt: "Hello")
        let keyedRequest = try #require(headerTransport.requests.first)
        #expect(keyedRequest.url.absoluteString == "https://gateway.example.com/proxy/v1/chat/completions")
        #expect(keyedRequest.headers["authorization"] == "Bearer local-secret")
        #expect(keyedRequest.headers["x-proxy-token"] == "proxy-token")

        // Custom Authorization is preserved when no API key is configured.
        let customAuth = try OpenAICompatibleProvider(
            baseURL: try url("https://gateway.example.com/v1/"),
            headers: HTTPHeaders(["Authorization": "Custom token"]),
            transport: headerTransport
        )
        _ = try await generateText(model: customAuth.chat("llama3.2"), prompt: "Hello")
        let customRequest = try #require(headerTransport.requests.dropFirst().first)
        #expect(customRequest.url.absoluteString == "https://gateway.example.com/v1/chat/completions")
        #expect(customRequest.headers["authorization"] == "Custom token")
    }

    @Test func lmStudioStreamsToolCallsAndUsageWithExplicitCapabilities() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("lmstudio-tool-call.sse", chunkSize: 19)])
        let provider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(tools: true, streamedUsage: true),
            transport: transport
        )
        let model = provider.chat("qwen2.5-7b-instruct")
        #expect(model.capabilities == ModelCapabilities(streaming: true, tools: true, structuredOutput: false))
        let descriptor = ToolDescriptor(
            name: "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            schema: TestTools.airportSchema()
        )
        let events = try await collectModelEvents(model.stream(ModelRequest(
            messages: [.user("Which city does SFO serve?")],
            tools: [descriptor]
        )))
        let started = events.compactMap { event -> ToolInputStarted? in
            if case .toolInputStarted(let value) = event { return value }
            return nil
        }
        #expect(started == [ToolInputStarted(callID: "call_lm_1", name: "lookup_airport")])
        let inputDeltas = events.compactMap { event -> ToolInputDelta? in
            if case .toolInputDelta(let value) = event { return value }
            return nil
        }
        #expect(inputDeltas == [ToolInputDelta(callID: "call_lm_1", delta: "{\"code\":\"SFO\"}")])
        let step = try #require(events.compactMap { event -> ModelStep? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(step.toolCalls == [ToolCall(callID: "call_lm_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))])
        #expect(step.finishReason == .toolCalls)
        #expect(step.usage == TokenUsage(inputTokens: 31, outputTokens: 11, totalTokens: 42))
        try expectRequestMatchesGolden(try #require(transport.requests.first), "compatible-lmstudio-tool-stream-request.json")
    }

    @Test func compatibleToolLoopStreamsAndSendsToolResults() async throws {
        let transport = RecordingTransport(stubs: [
            try .sseFile("lmstudio-tool-call.sse", chunkSize: 25),
            try .sseFile("ollama-chat.sse"),
        ])
        let provider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(tools: true, streamedUsage: true),
            transport: transport
        )
        let model = provider.chat("qwen2.5-7b-instruct")
        let calls = LockedBox<[AirportInput]>([])
        let lookup = TestTools.lookupAirport { input in
            calls.withLock { $0.append(input) }
        }

        let events = try await collectRunEvents(streamText(
            model: model,
            prompt: "Which city does SFO serve?",
            tools: [lookup]
        ))

        #expect(calls.value == [AirportInput(code: "SFO")])
        let started = events.compactMap { event -> ToolInputStarted? in
            if case .toolInputStarted(let value) = event { return value }
            return nil
        }
        #expect(started == [ToolInputStarted(callID: "call_lm_1", name: "lookup_airport")])
        let toolResults = events.compactMap { event -> ToolResult? in
            if case .toolResult(let value) = event { return value }
            return nil
        }
        #expect(toolResults == [ToolResult(callID: "call_lm_1", toolName: "lookup_airport", outcome: .success(.object(["city": .string("San Francisco")])))])
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(finish.text == "Local answer.")
        #expect(finish.finishReason == .stop)
        #expect(finish.steps.count == 2)
        #expect(transport.requestCount == 2)

        let secondRequest = try #require(transport.requests.dropFirst().first)
        let secondBody = try JSONValue(parsing: try #require(secondRequest.body))
        let messages = try #require(secondBody["messages"]?.arrayValue)
        #expect(messages.count == 3)
        guard case .object(let assistant) = messages[1] else {
            Issue.record("Expected assistant message in second request.")
            return
        }
        #expect(assistant["role"] == .string("assistant"))
        #expect(assistant["content"] == .null)
        let toolCalls = try #require(assistant["tool_calls"]?.arrayValue)
        #expect(toolCalls.first?["id"] == .string("call_lm_1"))
        #expect(messages[2] == .object([
            "role": .string("tool"),
            "tool_call_id": .string("call_lm_1"),
            "content": .string("{\"city\":\"San Francisco\"}"),
        ]))
    }

    @Test func nonStrictAndStrictStructuredOutputModes() async throws {
        // Non-strict structured output matches the non-strict golden.
        let nonStrictTransport = RecordingTransport(stubs: [try .okFile("chat-structured.json")])
        let nonStrictProvider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(structuredOutput: true),
            transport: nonStrictTransport
        )
        let nonStrictModel = nonStrictProvider.chat("qwen2.5-7b-instruct")
        #expect(nonStrictModel.capabilities.structuredOutput == true)
        #expect(nonStrictModel.capabilities.tools == false)
        let result = try await generateText(model: nonStrictModel, prompt: "Make a short pancake recipe.", output: recipeOutput())
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
        try expectRequestMatchesGolden(try #require(nonStrictTransport.requests.first), "compatible-structured-nonstrict-request.json")

        // Non-strict mode allows non-object roots because the schema is passed through verbatim.
        let arrayTransport = RecordingTransport(stubs: [
            .status(200, body: "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"[\\\"a\\\",\\\"b\\\"]\"},\"finish_reason\":\"stop\"}]}")
        ])
        let arrayProvider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(structuredOutput: true),
            transport: arrayTransport
        )
        let arrayOutput = Output.array(String.self, name: "items", elementSchema: .string())
        let arrayResult = try await generateText(model: arrayProvider.chat("qwen2.5-7b-instruct"), prompt: "List items.", output: arrayOutput)
        #expect(arrayResult.output == ["a", "b"])
        let arrayRequest = try #require(arrayTransport.requests.first)
        let arrayBody = try JSONValue(parsing: try #require(arrayRequest.body))
        let arrayFormat = try #require(arrayBody["response_format"]?["json_schema"])
        #expect(arrayFormat["strict"] == nil)
        #expect(arrayFormat["schema"] == .object(["type": .string("array"), "items": .object(["type": .string("string")])]))

        // Strict mode lowers optional fields to required nullable fields.
        let strictTransport = RecordingTransport(stubs: [try .okFile("chat-structured.json")])
        let strictProvider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(structuredOutput: true, strictSchemas: true),
            transport: strictTransport
        )
        let strictModel = strictProvider.chat("qwen2.5-7b-instruct")
        _ = try await generateText(model: strictModel, prompt: "Make a short pancake recipe.", output: recipeOutput())
        let strictRequest = try #require(strictTransport.requests.first)
        let strictBody = try JSONValue(parsing: try #require(strictRequest.body))
        let strictFormat = try #require(strictBody["response_format"]?["json_schema"])
        #expect(strictFormat["strict"] == .bool(true))
        let strictSchema = try #require(strictFormat["schema"])
        #expect(strictSchema["additionalProperties"] == .bool(false))
        let required = try #require(strictSchema["required"]?.arrayValue)
        #expect(required == [.string("difficulty"), .string("ingredients"), .string("notes"), .string("title")])
        #expect(strictSchema["properties"]?["notes"] == .object([
            "anyOf": .array([.object(["type": .string("string")]), .object(["type": .string("null")])])
        ]))
        #expect(strictSchema["properties"]?["difficulty"]?["anyOf"]?.arrayValue?.first == .object([
            "type": .string("string"),
            "enum": .array([.string("easy"), .string("medium"), .string("hard")]),
        ]))

        // Strict mode rejects non-object roots before transport.
        let rootTransport = RecordingTransport(stubs: [])
        let rootProvider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(structuredOutput: true, strictSchemas: true),
            transport: rootTransport
        )
        let rootError = await captureError {
            _ = try await generateText(model: rootProvider.chat("qwen2.5-7b-instruct"), prompt: "List items.", output: arrayOutput)
        }
        expectAIError(rootError, kind: .unsupportedCapability, messageContains: "root .object")
        #expect(rootTransport.requestCount == 0)

        // Per-model options override provider-level capabilities.
        let overrideModel = arrayProvider.chat(
            "vision-model",
            options: OpenAIChatOptions(tools: true, structuredOutput: true, streamedUsage: false, strictSchemas: true)
        )
        #expect(overrideModel.capabilities == ModelCapabilities(streaming: true, tools: true, structuredOutput: true))
        #expect(overrideModel.identity == ModelIdentity(providerID: "openai-compatible", modelID: "vision-model"))
    }

    @Test func compatibleStructuredOutputStreams() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("chat-structured.sse", chunkSize: 12)])
        let provider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:1234/v1"),
            capabilities: OpenAICompatibleCapabilities(structuredOutput: true),
            transport: transport
        )
        let events = try await collectRunEvents(streamText(
            model: provider.chat("qwen2.5-7b-instruct"),
            prompt: "Make a short pancake recipe.",
            output: recipeOutput()
        ))
        let result = try #require(events.compactMap { event -> GenerationResult<Recipe>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
    }

    @Test func compatibleErrorsCarryProviderIdentity() async throws {
        let noRetry = AIRuntime(retry: .none)
        let provider = try OpenAICompatibleProvider(
            baseURL: try url("http://127.0.0.1:11434/v1"),
            transport: RecordingTransport(stubs: [
                .status(
                    401,
                    body: try FixtureLoader.string("error-auth.json"),
                    headers: HTTPHeaders(["Content-Type": "application/json", "x-request-id": "req_compat_auth"])
                ),
                .status(429, body: try FixtureLoader.string("error-quota.json")),
                .status(429, body: "", headers: HTTPHeaders(["retry-after": "3"])),
                .status(500, body: "unavailable"),
                .failure(URLError(.cannotConnectToHost)),
                .failure(URLError(.cannotConnectToHost)),
            ])
        )
        let model = provider.chat("llama3.2")
        let authError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: noRetry)
        }
        let authAI = expectAIError(authError, kind: .providerAuthentication, messageContains: "invalid_api_key")
        #expect(authAI?.providerID == "openai-compatible")
        #expect(authAI?.modelID == "llama3.2")
        #expect(authAI?.requestID == "req_compat_auth")
        #expect(authAI?.message.contains("sk-secret-key") != true)

        let quotaError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: noRetry)
        }
        expectAIError(quotaError, kind: .providerQuota)

        let rateError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: noRetry)
        }
        let rateAI = expectAIError(rateError, kind: .providerStatus(429))
        #expect(rateAI?.retryAfter == .seconds(3))
        #expect(rateAI?.isRetryable == true)

        let streamError = await captureError {
            let events = try await collectRunEvents(streamText(model: model, prompt: "Hi", runtime: noRetry))
            _ = events
        }
        expectAIError(streamError, kind: .providerStatus(500))

        let transportError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: noRetry)
        }
        let transportAI = expectAIError(transportError, kind: .transport)
        #expect(transportAI?.providerID == "openai-compatible")
        #expect(transportAI?.modelID == "llama3.2")

        let streamTransportError = await captureError {
            let events = try await collectRunEvents(streamText(model: model, prompt: "Hi", runtime: noRetry))
            _ = events
        }
        let streamTransportAI = expectAIError(streamTransportError, kind: .transport)
        #expect(streamTransportAI?.providerID == "openai-compatible")
        #expect(streamTransportAI?.modelID == "llama3.2")
    }
}