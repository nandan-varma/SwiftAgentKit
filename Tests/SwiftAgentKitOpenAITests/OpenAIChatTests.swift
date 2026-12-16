import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI Chat Completions")
struct OpenAIChatTests {
    private let recipeSchema: Schema = .object([
        "title": .required(.string(minLength: 1, maxLength: 80)),
        "ingredients": .required(.array(of: .string(), minItems: 1)),
        "notes": .optional(.string()),
        "difficulty": .optional(.string(allowed: ["easy", "medium", "hard"])),
    ])

    private func recipeOutput() -> Output.Object<Recipe> {
        Output.object(Recipe.self, name: "recipe", schema: recipeSchema)
    }

    @Test func generateTextMapsTextUsageAndHeaders() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("chat-text.json")])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")

        let result = try await generateText(
            model: model,
            prompt: "Say hello.",
            instructions: "Be brief."
        )

        #expect(result.text == "Hello from chat.")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(
            inputTokens: 10,
            outputTokens: 4,
            totalTokens: 14,
            cachedInputTokens: 2,
            reasoningTokens: 0
        ))
        #expect(model.identity == ModelIdentity(providerID: "openai", modelID: "gpt-4o-mini"))
        #expect(model.capabilities == ModelCapabilities(streaming: true, tools: true, structuredOutput: true))
        #expect(result.conversation.continuation == nil)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "chat-text-request.json")
    }

    @Test func generateParamsAndFinishReasons() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("chat-text.json")])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let step = try await model.generate(ModelRequest(
            messages: [.user("Hello")],
            instructions: "Be brief.",
            temperature: 0.3,
            topP: 0.8,
            maxOutputTokens: 32,
            stopSequences: ["END"]
        ))
        #expect(step.text == "Hello from chat.")
        #expect(step.finishReason == .stop)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "chat-params-request.json")

        // Ollama-style quirk: finish_reason "stop" with tool calls maps to toolCalls.
        let quirkTransport = RecordingTransport(stubs: [try .okFile("chat-stop-with-tool-calls.json")])
        let quirkStep = try await makeProvider(transport: quirkTransport).chat("gpt-4o-mini").generate(ModelRequest(messages: [.user("Hi")]))
        #expect(quirkStep.finishReason == .toolCalls)
        #expect(quirkStep.toolCalls == [ToolCall(callID: "call_quirk_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))])

        // Unknown finish reasons are preserved.
        let unknownTransport = RecordingTransport(stubs: [try .okFile("chat-unknown-finish.json")])
        let unknownStep = try await makeProvider(transport: unknownTransport).chat("gpt-4o-mini").generate(ModelRequest(messages: [.user("Hi")]))
        #expect(unknownStep.finishReason == .unknown("pause"))
        #expect(unknownStep.text == "Hmm.")
        #expect(unknownStep.usage == TokenUsage())

        let inlineCases: [(finish: String, expected: FinishReason)] = [
            ("length", .length),
            ("content_filter", .contentFilter),
            ("function_call", .toolCalls),
        ]
        for item in inlineCases {
            let body: String
            if item.finish == "function_call" {
                body = "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_fn\",\"type\":\"function\",\"function\":{\"name\":\"lookup_airport\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"function_call\"}]}"
            } else {
                body = "{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"Partial\"},\"finish_reason\":\"\(item.finish)\"}]}"
            }
            let inlineTransport = RecordingTransport(stubs: [.status(200, body: body)])
            let inlineStep = try await makeProvider(transport: inlineTransport).chat("gpt-4o-mini").generate(ModelRequest(messages: [.user("Hi")]))
            #expect(inlineStep.finishReason == item.expected, "finish reason for \(item.finish)")
        }
    }

    @Test func streamsTextDeltasUsageAndDoneMarker() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("chat-text.sse", chunkSize: 13)])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")

        let events = try await collectRunEvents(streamText(model: model, prompt: "Say hello."))
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Hello", " from chat."])
        let result = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(result.text == "Hello from chat.")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(
            inputTokens: 10,
            outputTokens: 4,
            totalTokens: 14,
            cachedInputTokens: 2,
            reasoningTokens: 0
        ))
        if let last = events.last, case .finish = last {
            // Expected terminal event.
        } else {
            Issue.record("Expected .finish to be the final event.")
        }
        try expectRequestMatchesGolden(try #require(transport.requests.first), "chat-text-stream-request.json")
    }

    @Test func toolLoopSendsAssistantToolCallsAndToolMessages() async throws {
        let transport = RecordingTransport(stubs: [
            try .okFile("chat-tool-call.json"),
            try .okFile("chat-text.json"),
        ])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let calls = LockedBox<[AirportInput]>([])
        let lookup = TestTools.lookupAirport { input in
            calls.withLock { $0.append(input) }
        }

        let result = try await generateText(
            model: model,
            prompt: "Which city does JFK serve?",
            instructions: "Use the tool.",
            tools: [lookup],
            stopWhen: .stepCount(4)
        )

        #expect(calls.value == [AirportInput(code: "JFK")])
        #expect(result.text == "Hello from chat.")
        #expect(result.steps.count == 2)
        #expect(result.steps[0].finishReason == .toolCalls)
        #expect(result.steps[0].toolCalls == [ToolCall(callID: "call_chat_1", name: "lookup_airport", arguments: .object(["code": .string("JFK")]))])
        #expect(result.steps[0].toolResults == [ToolResult(callID: "call_chat_1", toolName: "lookup_airport", outcome: .success(.object(["city": .string("New York")])))])
        #expect(result.steps[1].finishReason == .stop)
        #expect(result.usage == TokenUsage(inputTokens: 30, outputTokens: 13, totalTokens: 43))
        #expect(transport.requestCount == 2)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "chat-tool-loop-step1-request.json")
        try expectRequestMatchesGolden(try #require(transport.requests.dropFirst().first), "chat-tool-loop-step2-request.json")
    }

    @Test func structuredOutputUsesJsonSchemaAndDecodes() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("chat-structured.json")])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let result = try await generateText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput()
        )
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
        #expect(result.finishReason == .stop)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "chat-structured-request.json")
    }

    @Test func structuredOutputStreamsPartialsAndFinish() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("chat-structured.sse", chunkSize: 10)])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let events = try await collectRunEvents(streamText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput()
        ))
        let partials = events.compactMap { event -> JSONValue? in
            if case .partial(let value) = event { return value }
            return nil
        }
        #expect(!partials.isEmpty)
        #expect(partials.contains { $0["title"]?.stringValue == "Pancakes" })
        #expect(partials.last == .object([
            "title": .string("Pancakes"),
            "ingredients": .array([.string("flour"), .string("milk"), .string("egg")]),
        ]))
        let result = try #require(events.compactMap { event -> GenerationResult<Recipe>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
        #expect(result.finishReason == .stop)
    }

    @Test func streamsToolCallsByIndexAndAssemblesArguments() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("chat-tool-call.sse", chunkSize: 16)])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let events = try await collectModelEvents(model.stream(ModelRequest(messages: [.user("Which city does JFK serve?")])))

        let started = events.compactMap { event -> ToolInputStarted? in
            if case .toolInputStarted(let value) = event { return value }
            return nil
        }
        #expect(started == [ToolInputStarted(callID: "call_chat_1", name: "lookup_airport")])
        let inputDeltas = events.compactMap { event -> ToolInputDelta? in
            if case .toolInputDelta(let value) = event { return value }
            return nil
        }
        #expect(inputDeltas == [
            ToolInputDelta(callID: "call_chat_1", delta: "{\"code\":"),
            ToolInputDelta(callID: "call_chat_1", delta: "\"JFK\"}"),
        ])
        let step = try #require(events.compactMap { event -> ModelStep? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(step.parts == [.toolCall(ToolCall(callID: "call_chat_1", name: "lookup_airport", arguments: .object(["code": .string("JFK")])))])
        #expect(step.finishReason == .toolCalls)
        #expect(step.usage == TokenUsage(inputTokens: 20, outputTokens: 9, totalTokens: 29))
        #expect(step.continuation == nil)
    }

    @Test func streamsMultipleInterleavedToolCallsOrderedByIndex() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("chat-multi-tool.sse", chunkSize: 21)])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let events = try await collectModelEvents(model.stream(ModelRequest(messages: [.user("Check SFO and UTC.")])))

        let started = events.compactMap { event -> ToolInputStarted? in
            if case .toolInputStarted(let value) = event { return value }
            return nil
        }
        #expect(started == [
            ToolInputStarted(callID: "call_A", name: "lookup_airport"),
            ToolInputStarted(callID: "call_B", name: "current_time"),
        ])
        let inputDeltas = events.compactMap { event -> ToolInputDelta? in
            if case .toolInputDelta(let value) = event { return value }
            return nil
        }
        #expect(inputDeltas == [
            ToolInputDelta(callID: "call_B", delta: "{\"zone\":\"UTC\"}"),
            ToolInputDelta(callID: "call_A", delta: "{\"code\":\"SFO\"}"),
        ])
        let step = try #require(events.compactMap { event -> ModelStep? in
            if case .finish(let value) = event { return value }
            return nil
        }.first)
        #expect(step.toolCalls == [
            ToolCall(callID: "call_A", name: "lookup_airport", arguments: .object(["code": .string("SFO")])),
            ToolCall(callID: "call_B", name: "current_time", arguments: .object(["zone": .string("UTC")])),
        ])
        #expect(step.finishReason == .toolCalls)
        #expect(step.usage == TokenUsage())
    }

    @Test func refusalIsMappedForTextAndStructuredOutput() async throws {
        let transport = RecordingTransport(stubs: [
            try .okFile("chat-refusal.json"),
            try .okFile("chat-refusal.json"),
            try .sseFile("chat-refusal.sse"),
            try .sseFile("chat-refusal.sse"),
        ])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")

        let textResult = try await generateText(model: model, prompt: "Do something disallowed.")
        #expect(textResult.finishReason == .refusal)
        #expect(textResult.text == "I cannot help with that.")
        let structuredError = await captureError {
            _ = try await generateText(model: model, prompt: "Do something disallowed.", output: recipeOutput())
        }
        expectAIError(structuredError, kind: .refusal)

        let streamEvents = try await collectRunEvents(streamText(model: model, prompt: "Do something disallowed."))
        let deltas = streamEvents.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["I cannot ", "help with that."])
        let finish = try #require(streamEvents.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }.first)
        #expect(finish.finishReason == .refusal)
        #expect(finish.text == "I cannot help with that.")

        let structuredStreamError = await captureError {
            let events = try await collectRunEvents(streamText(model: model, prompt: "Do something disallowed.", output: recipeOutput()))
            _ = events
        }
        expectAIError(structuredStreamError, kind: .refusal)
    }

    @Test func malformedChatResponsesAndStreamsFailLoudly() async throws {
        let chatErrorCases: [(fixture: String, messageContains: String)] = [
            ("chat-missing-choice-zero.json", "choice 0"),
            ("chat-tool-finish-no-calls.json", "proposed no tool calls"),
        ]
        for item in chatErrorCases {
            let transport = RecordingTransport(stubs: [try .okFile(item.fixture)])
            let error = await captureError {
                _ = try await generateText(model: makeProvider(transport: transport).chat("gpt-4o-mini"), prompt: "Hi")
            }
            expectAIError(error, kind: .malformedProtocol, messageContains: item.messageContains)
        }

        let streamErrorCases: [(fixture: String, messageContains: String)] = [
            ("chat-invalid-args.sse", "arguments were not valid JSON"),
            ("chat-no-done.sse", "[DONE]"),
            ("chat-tool-no-id.sse", "without an id"),
            ("chat-tool-id-changed.sse", "changed its id"),
            ("chat-tool-finish-no-calls.sse", "proposed no tool calls"),
            ("chat-tool-length.sse", "incomplete finish reason"),
        ]
        for item in streamErrorCases {
            let transport = RecordingTransport(stubs: [try .sseFile(item.fixture)])
            let model = makeProvider(transport: transport).chat("gpt-4o-mini")
            let error = await captureError {
                _ = try await collectModelEvents(model.stream(ModelRequest(messages: [.user("Hi")])))
            }
            expectAIError(error, kind: .malformedProtocol, messageContains: item.messageContains)
        }

        // Stream error payload maps to providerRejected with the request ID.
        let errorStreamTransport = RecordingTransport(stubs: [
            .init(
                statusCode: 200,
                headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-request-id": "req_chat_stream_err"]),
                body: try FixtureLoader.data("chat-error.sse"),
                chunks: nil
            )
        ])
        let errorStream = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: errorStreamTransport).chat("gpt-4o-mini").stream(ModelRequest(messages: [.user("Hi")])))
        }
        let streamAI = expectAIError(errorStream, kind: .providerRejected, messageContains: "server_error")
        #expect(streamAI?.requestID == "req_chat_stream_err")

        // Stream ending with [DONE] but no finish reason and missing finish_reason payloads fail.
        let noFinishTransport = RecordingTransport(stubs: [
            .sse("data: {\"id\":\"x\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hi\"},\"finish_reason\":null}]}\n\ndata: [DONE]\n\n")
        ])
        let noFinish = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: noFinishTransport).chat("gpt-4o-mini").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(noFinish, kind: .malformedProtocol, messageContains: "finish_reason")

        // Invalid JSON args, missing arguments and invalid payloads in non-stream responses.
        let inlineErrorCases: [(body: String, messageContains: String)] = [
            ("{oops", "not valid JSON"),
            ("{\"choices\":[]}", "choice 0"),
            ("{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup_airport\",\"arguments\":\"{\\\"code\\\":\"}}]},\"finish_reason\":\"tool_calls\"}]}", "arguments were not valid JSON"),
            ("{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":42},\"finish_reason\":\"stop\"}]}", "content"),
            ("{\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"Hi\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":\"many\"}}", "prompt_tokens"),
        ]
        for item in inlineErrorCases {
            let transport = RecordingTransport(stubs: [.status(200, body: item.body)])
            let error = await captureError {
                _ = try await generateText(model: makeProvider(transport: transport).chat("gpt-4o-mini"), prompt: "Hi")
            }
            expectAIError(error, kind: .malformedProtocol, messageContains: item.messageContains)
        }
    }

    @Test func preflightChecksCapabilitiesAndRequestShape() async throws {
        let transport = RecordingTransport(stubs: [])
        let provider = makeProvider(transport: transport)

        // Streaming disabled.
        let noStreamModel = provider.chat("gpt-4o-mini", options: OpenAIChatOptions(streaming: false))
        #expect(noStreamModel.capabilities.streaming == false)
        let streamDisabled = await captureError {
            _ = try await collectRunEvents(streamText(model: noStreamModel, prompt: "Hi"))
        }
        expectAIError(streamDisabled, kind: .unsupportedCapability, messageContains: "streaming")

        // Tools disabled.
        let noToolsModel = provider.chat("gpt-4o-mini", options: OpenAIChatOptions(tools: false))
        let toolsDisabled = await captureError {
            _ = try await generateText(model: noToolsModel, prompt: "Hi", tools: [TestTools.lookupAirport()])
        }
        expectAIError(toolsDisabled, kind: .unsupportedCapability, messageContains: "tools")

        // Structured output disabled.
        let noStructuredModel = provider.chat("gpt-4o-mini", options: OpenAIChatOptions(structuredOutput: false))
        let structuredDisabled = await captureError {
            _ = try await generateText(model: noStructuredModel, prompt: "Hi", output: recipeOutput())
        }
        expectAIError(structuredDisabled, kind: .unsupportedCapability, messageContains: "structured output")

        // Direct model call is also guarded.
        let directModel = provider.chat("gpt-4o-mini", options: OpenAIChatOptions(tools: false))
        let directTools = await captureError {
            _ = try await directModel.generate(ModelRequest(messages: [.user("Hi")], tools: [ToolDescriptor(name: "t", description: "", schema: TestTools.airportSchema())]))
        }
        expectAIError(directTools, kind: .unsupportedCapability, messageContains: "tools")

        // Structured output and tools combined are rejected.
        let combined = await captureError {
            _ = try await directModel.generate(ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "recipe", schema: recipeSchema),
                tools: [ToolDescriptor(name: "t", description: "", schema: TestTools.airportSchema())]
            ))
        }
        expectAIError(combined, kind: .unsupportedCapability, messageContains: "Combining tools")
        #expect(transport.requestCount == 0)

        // Non-object root for strict structured output.
        let strictModel = provider.chat("gpt-4o-mini")
        let arrayOutput = Output.array(String.self, name: "items", elementSchema: .string())
        let rootError = await captureError {
            _ = try await generateText(model: strictModel, prompt: "Hi", output: arrayOutput)
        }
        let rootAI = expectAIError(rootError, kind: .unsupportedCapability, messageContains: "root .object")
        #expect(rootAI?.path == "/")

        // Tool schema root must be an object.
        let badTool = tool("bad_tool", description: "Bad schema.", input: AirportInput.self, schema: .string()) { _, _ in
            Airport(city: "Nowhere")
        }
        let toolRootError = await captureError {
            _ = try await generateText(model: strictModel, prompt: "Hi", tools: [badTool])
        }
        expectAIError(toolRootError, kind: .configuration, messageContains: "root .object")

        // Invalid structured output name.
        let badName = Output.object(Recipe.self, name: "recipe with spaces", schema: recipeSchema)
        let nameError = await captureError {
            _ = try await generateText(model: strictModel, prompt: "Hi", output: badName)
        }
        expectAIError(nameError, kind: .configuration, messageContains: "Structured output names")

        // Invalid sampling values.
        let temperatureError = await captureError {
            _ = try await strictModel.generate(ModelRequest(messages: [.user("Hi")], temperature: -1))
        }
        expectAIError(temperatureError, kind: .configuration, messageContains: "temperature")
        let topPError = await captureError {
            _ = try await strictModel.generate(ModelRequest(messages: [.user("Hi")], topP: 0))
        }
        expectAIError(topPError, kind: .configuration, messageContains: "topP")

        // Chat completions do not accept continuation envelopes.
        let continuation = ModelContinuation(
            formatVersion: 1,
            providerID: "openai",
            modelID: "gpt-4o-mini",
            payload: .object(["kind": .string("responses"), "version": .number(1), "anchor": .number(1), "items": .array([])])
        )
        let continuationError = await captureError {
            _ = try await generateText(
                model: strictModel,
                conversation: Conversation(messages: [.user("Hi"), .assistant("Hello")], continuation: continuation)
            )
        }
        expectAIError(continuationError, kind: .unsupportedCapability, messageContains: "continuation")

        // Invalid message part placement fails before transport.
        let badRoles = Conversation(messages: [
            .user(parts: [.toolCall(ToolCall(callID: "call_1", name: "t", arguments: .object([:])))])
        ])
        let roleError = await captureError {
            _ = try await generateText(model: strictModel, conversation: badRoles)
        }
        expectAIError(roleError, kind: .configuration, messageContains: "assistant message")

        let badAssistant = Conversation(messages: [
            .assistant(parts: [.toolResult(ToolResult(callID: "call_1", toolName: "t", outcome: .failure(ToolFailure(code: .executionFailed, message: "failed"))))])
        ])
        let assistantError = await captureError {
            _ = try await generateText(model: strictModel, conversation: badAssistant)
        }
        expectAIError(assistantError, kind: .configuration, messageContains: "user message")

        // Empty tool names fail preflight.
        let duplicateToolDescriptors = ModelRequest(
            messages: [.user("Hi")],
            tools: [
                ToolDescriptor(name: "dup", description: "", schema: TestTools.airportSchema()),
                ToolDescriptor(name: "dup", description: "", schema: TestTools.airportSchema()),
            ]
        )
        let duplicateError = await captureError {
            _ = try await strictModel.generate(duplicateToolDescriptors)
        }
        expectAIError(duplicateError, kind: .configuration, messageContains: "Duplicate tool")

        // Empty messages.
        let emptyError = await captureError {
            _ = try await strictModel.generate(ModelRequest(messages: []))
        }
        expectAIError(emptyError, kind: .configuration, messageContains: "messages")

        #expect(transport.requestCount == 0)
    }

    @Test func encodesPortableToolHistoryAndEmptyInstructions() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("chat-text.json")])
        let model = makeProvider(transport: transport).chat("gpt-4o-mini")
        let conversation = Conversation(messages: [
            .user("Which airport?"),
            .assistant(parts: [
                .text("Checking."),
                .toolCall(ToolCall(callID: "call_old", name: "lookup_airport", arguments: .object(["code": .string("JFK")]))),
            ]),
            .user(parts: [
                .toolResult(ToolResult(callID: "call_old", toolName: "lookup_airport", outcome: .success(.object(["city": .string("New York")])))),
                .text("Thanks"),
            ]),
        ])
        _ = try await generateText(model: model, conversation: conversation, instructions: "")
        let request = try #require(transport.requests.first)
        let body = try JSONValue(parsing: try #require(request.body))
        let messages = try #require(body["messages"]?.arrayValue)
        #expect(messages.count == 4)
        #expect(messages[0] == .object(["role": .string("user"), "content": .string("Which airport?")]))
        #expect(messages[1] == .object([
            "role": .string("assistant"),
            "content": .string("Checking."),
            "tool_calls": .array([.object([
                "id": .string("call_old"),
                "type": .string("function"),
                "function": .object(["name": .string("lookup_airport"), "arguments": .string("{\"code\":\"JFK\"}")]),
            ])]),
        ]))
        #expect(messages[2] == .object([
            "role": .string("tool"),
            "tool_call_id": .string("call_old"),
            "content": .string("{\"city\":\"New York\"}"),
        ]))
        #expect(messages[3] == .object(["role": .string("user"), "content": .string("Thanks")]))
        #expect(body["max_tokens"] == nil)
        #expect(body["max_completion_tokens"] == nil)
    }

    @Test func httpErrorsMapAndEnrichForChat() async throws {
        let noRetry = AIRuntime(retry: .none)
        let authTransport = RecordingTransport(stubs: [
            .status(
                401,
                body: try FixtureLoader.string("error-auth.json"),
                headers: HTTPHeaders(["Content-Type": "application/json", "x-request-id": "req_chat_auth"])
            ),
        ])
        let authError = await captureError {
            _ = try await generateText(model: makeProvider(transport: authTransport).chat("gpt-4o-mini"), prompt: "Hi", runtime: noRetry)
        }
        let authAI = expectAIError(authError, kind: .providerAuthentication, messageContains: "invalid_api_key")
        #expect(authAI?.providerID == "openai")
        #expect(authAI?.modelID == "gpt-4o-mini")
        #expect(authAI?.requestID == "req_chat_auth")
        #expect(authAI?.message.contains("sk-secret-key") != true)

        let quotaTransport = RecordingTransport(stubs: [
            .status(429, body: try FixtureLoader.string("error-quota.json"))
        ])
        let quotaError = await captureError {
            _ = try await generateText(model: makeProvider(transport: quotaTransport).chat("gpt-4o-mini"), prompt: "Hi", runtime: noRetry)
        }
        expectAIError(quotaError, kind: .providerQuota)

        let badRequestTransport = RecordingTransport(stubs: [
            .status(400, body: try FixtureLoader.string("error-bad-request.json"))
        ])
        let badRequestError = await captureError {
            _ = try await generateText(model: makeProvider(transport: badRequestTransport).chat("gpt-4o-mini"), prompt: "Hi", runtime: noRetry)
        }
        expectAIError(badRequestError, kind: .providerStatus(400), messageContains: "invalid_value")

        // Rate limits are retried before any output when within the retry policy.
        let retryTransport = RecordingTransport(stubs: [
            .status(429, body: "", headers: HTTPHeaders(["retry-after-ms": "1"])),
            try .okFile("chat-text.json"),
        ])
        let retryRuntime = AIRuntime(retry: RetryPolicy(maxRetries: 1, initialDelay: .zero, maxDelay: .zero, jitter: .none))
        let result = try await generateText(
            model: makeProvider(transport: retryTransport).chat("gpt-4o-mini"),
            prompt: "Say hello.",
            instructions: "Be brief.",
            runtime: retryRuntime
        )
        #expect(result.text == "Hello from chat.")
        #expect(retryTransport.requestCount == 2)

        // Transport failure maps to .transport with provider context.
        let transportFailure = RecordingTransport(stubs: [.failure(URLError(.networkConnectionLost))])
        let failureError = await captureError {
            _ = try await generateText(model: makeProvider(transport: transportFailure).chat("gpt-4o-mini"), prompt: "Hi", runtime: noRetry)
        }
        let failureAI = expectAIError(failureError, kind: .transport)
        #expect(failureAI?.providerID == "openai")
        #expect(failureAI?.modelID == "gpt-4o-mini")
    }
}