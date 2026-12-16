import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI Responses API")
struct OpenAIResponsesTests {
    private let recipeSchema: Schema = .object([
        "title": .required(.string(minLength: 1, maxLength: 80)),
        "ingredients": .required(.array(of: .string(), minItems: 1)),
        "notes": .optional(.string()),
        "difficulty": .optional(.string(allowed: ["easy", "medium", "hard"])),
    ])

    private func recipeOutput() -> Output.Object<Recipe> {
        Output.object(Recipe.self, name: "recipe", schema: recipeSchema)
    }

    @Test func generateTextMapsPartsUsageAndContinuation() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("responses-text.json")])
        let provider = makeProvider(transport: transport)
        let model = provider.responses("gpt-4.1")

        let result = try await generateText(
            model: model,
            prompt: "Why is the sky blue?",
            instructions: "Be concise."
        )

        #expect(result.text == "Rayleigh scattering makes shorter blue wavelengths scatter more.")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(
            inputTokens: 18,
            outputTokens: 12,
            totalTokens: 30,
            cachedInputTokens: 4,
            reasoningTokens: 0
        ))
        #expect(result.steps.count == 1)
        #expect(result.conversation.messages.count == 2)
        #expect(result.conversation.messages[0] == .user("Why is the sky blue?"))
        #expect(result.conversation.messages[1].role == .assistant)
        #expect(result.conversation.messages[1].text == result.text)
        #expect(result.conversation.continuation?.providerID == "openai")
        #expect(result.conversation.continuation?.modelID == "gpt-4.1")
        #expect(model.identity == ModelIdentity(providerID: "openai", modelID: "gpt-4.1"))
        #expect(model.capabilities == ModelCapabilities(streaming: true, tools: true, structuredOutput: true))

        let request = try #require(transport.requests.first)
        try expectRequestMatchesGolden(request, "responses-text-request.json")
    }

    @Test func streamsTextDeltasThroughArbitraryByteChunks() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("responses-text.sse", chunkSize: 11)])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let events = try await collectRunEvents(streamText(
            model: model,
            prompt: "Why is the sky blue?",
            instructions: "Be concise."
        ))

        if case .stepStarted(let step)? = events.first {
            #expect(step == 1)
        } else {
            Issue.record("Expected .stepStarted(1) as the first event.")
        }
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Rayleigh ", "scattering ", "favors Café ☕ blue light."])

        let stepResults = events.compactMap { event -> StepResult? in
            if case .stepFinished(let step) = event { return step }
            return nil
        }
        #expect(stepResults.count == 1)
        #expect(stepResults.first?.text == "Rayleigh scattering favors Café ☕ blue light.")
        #expect(stepResults.first?.finishReason == .stop)
        #expect(stepResults.first?.usage == TokenUsage(
            inputTokens: 18,
            outputTokens: 9,
            totalTokens: 27,
            cachedInputTokens: 4,
            reasoningTokens: 0
        ))

        let finishes = events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }
        #expect(finishes.count == 1)
        #expect(finishes.first?.text == "Rayleigh scattering favors Café ☕ blue light.")
        #expect(finishes.first?.finishReason == .stop)
        #expect(finishes.first?.usage.outputTokens == 9)
        #expect(finishes.first?.conversation.continuation != nil)
        if let last = events.last, case .finish = last {
            // Expected terminal event.
        } else {
            Issue.record("Expected .finish to be the final stream event.")
        }

        let request = try #require(transport.requests.first)
        try expectRequestMatchesGolden(request, "responses-text-stream-request.json")
    }

    @Test func toolLoopReplaysReasoningAndFunctionCallItems() async throws {
        let transport = RecordingTransport(stubs: [
            try .okFile("responses-tool-call.json"),
            try .okFile("responses-text.json"),
        ])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let calls = LockedBox<[AirportInput]>([])
        let lookup = TestTools.lookupAirport { input in
            calls.withLock { $0.append(input) }
        }

        let result = try await generateText(
            model: model,
            prompt: "Which city does SFO serve?",
            instructions: "Use the tool.",
            tools: [lookup],
            stopWhen: .stepCount(4)
        )

        #expect(calls.value == [AirportInput(code: "SFO")])
        #expect(result.text == "Rayleigh scattering makes shorter blue wavelengths scatter more.")
        #expect(result.finishReason == .stop)
        #expect(result.steps.count == 2)
        #expect(result.steps[0].finishReason == .toolCalls)
        #expect(result.steps[0].toolCalls == [ToolCall(callID: "call_airport_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))])
        #expect(result.steps[0].toolResults == [ToolResult(callID: "call_airport_1", toolName: "lookup_airport", outcome: .success(.object(["city": .string("San Francisco")])))])
        #expect(result.steps[1].finishReason == .stop)
        #expect(result.usage == TokenUsage(
            inputTokens: 58,
            outputTokens: 27,
            totalTokens: 85,
            cachedInputTokens: 4,
            reasoningTokens: 5
        ))
        #expect(result.conversation.messages.count == 4)
        #expect(transport.requestCount == 2)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "responses-tool-loop-step1-request.json")
        try expectRequestMatchesGolden(try #require(transport.requests.dropFirst().first), "responses-tool-loop-step2-request.json")
    }

    @Test func streamingToolCallUsesCallIDForEventsAndItemIDForAssembly() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("responses-tool-call.sse", chunkSize: 17)])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let descriptor = ToolDescriptor(
            name: "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            schema: TestTools.airportSchema()
        )

        let events = try await collectModelEvents(model.stream(ModelRequest(
            messages: [.user("Which city does SFO serve?")],
            tools: [descriptor]
        )))

        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Let me ", "check."])

        let started = events.compactMap { event -> ToolInputStarted? in
            if case .toolInputStarted(let value) = event { return value }
            return nil
        }
        #expect(started == [ToolInputStarted(callID: "call_airport_1", name: "lookup_airport")])

        let inputDeltas = events.compactMap { event -> ToolInputDelta? in
            if case .toolInputDelta(let value) = event { return value }
            return nil
        }
        #expect(inputDeltas == [
            ToolInputDelta(callID: "call_airport_1", delta: "{\"code\":"),
            ToolInputDelta(callID: "call_airport_1", delta: "\"SFO\"}"),
        ])

        let finishes = events.compactMap { event -> ModelStep? in
            if case .finish(let step) = event { return step }
            return nil
        }
        #expect(finishes.count == 1)
        let step = try #require(finishes.first)
        #expect(step.parts == [
            .text("Let me check."),
            .toolCall(ToolCall(callID: "call_airport_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
        ])
        #expect(step.finishReason == .toolCalls)
        #expect(step.usage == TokenUsage(
            inputTokens: 40,
            outputTokens: 15,
            totalTokens: 55,
            cachedInputTokens: 0,
            reasoningTokens: 5
        ))
        let payload = try #require(step.continuation?.payload)
        let items = try #require(payload["items"]?.arrayValue)
        #expect(items.count == 3)
        #expect(items[0]["type"]?.stringValue == "reasoning")
        #expect(items[0]["encrypted_content"]?.stringValue == "enc_reasoning_blob_stream_1")

        try expectRequestMatchesGolden(try #require(transport.requests.first), "responses-tool-stream-request.json")
    }

    @Test func streamingMultipleToolCallsMapsDeltasByOutputIndex() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("responses-multi-tool.sse", chunkSize: 23)])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let events = try await collectModelEvents(model.stream(ModelRequest(messages: [.user("Check JFK airport and UTC time.")])))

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
            ToolInputDelta(callID: "call_B", delta: "{\"zone\":"),
            ToolInputDelta(callID: "call_A", delta: "{\"code\":"),
            ToolInputDelta(callID: "call_B", delta: "\"UTC\"}"),
            ToolInputDelta(callID: "call_A", delta: "\"JFK\"}"),
        ])

        let finishes = events.compactMap { event -> ModelStep? in
            if case .finish(let step) = event { return step }
            return nil
        }
        let step = try #require(finishes.first)
        #expect(step.toolCalls == [
            ToolCall(callID: "call_A", name: "lookup_airport", arguments: .object(["code": .string("JFK")])),
            ToolCall(callID: "call_B", name: "current_time", arguments: .object(["zone": .string("UTC")])),
        ])
        #expect(step.finishReason == .toolCalls)
        #expect(step.usage == TokenUsage(inputTokens: 30, outputTokens: 20, totalTokens: 50))
    }

    @Test func structuredOutputUsesStrictSchemaAndDecodes() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("responses-structured.json")])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let result = try await generateText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput()
        )

        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
        #expect(result.finishReason == .stop)
        #expect(result.steps.first?.usage == TokenUsage(inputTokens: 25, outputTokens: 14, totalTokens: 39))
        try expectRequestMatchesGolden(try #require(transport.requests.first), "responses-structured-request.json")
    }

    @Test func structuredOutputStreamsPartialSnapshotsAndValidatedResult() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("responses-structured.sse", chunkSize: 9)])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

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

        let finishes = events.compactMap { event -> GenerationResult<Recipe>? in
            if case .finish(let result) = event { return result }
            return nil
        }
        #expect(finishes.count == 1)
        #expect(finishes.first?.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk", "egg"]))
        #expect(finishes.first?.finishReason == .stop)
        #expect(finishes.first?.usage == TokenUsage(inputTokens: 25, outputTokens: 14, totalTokens: 39))
    }

    @Test func structuredOutputRejectsUnsupportedRootBeforeTransport() async throws {
        let transport = RecordingTransport(stubs: [])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let output = Output.array(String.self, name: "ingredients", elementSchema: .string())

        let error = await captureError {
            _ = try await generateText(model: model, prompt: "List ingredients.", output: output)
        }
        let aiError = expectAIError(error, kind: .unsupportedCapability, messageContains: "root .object")
        #expect(aiError?.path == "/")
        #expect(transport.requestCount == 0)

        let streamError = await captureError {
            let events = try await collectRunEvents(streamText(model: model, prompt: "List ingredients.", output: output))
            _ = events
        }
        expectAIError(streamError, kind: .unsupportedCapability, messageContains: "root .object")
        #expect(transport.requestCount == 0)
    }

    @Test func preflightRejectsUnsupportedRequestsBeforeTransport() async throws {
        let transport = RecordingTransport(stubs: [])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        // Stop sequences are not part of the Responses API.
        let stopError = await captureError {
            _ = try await model.generate(ModelRequest(messages: [.user("Hello")], stopSequences: ["END"]))
        }
        expectAIError(stopError, kind: .unsupportedCapability, messageContains: "stop sequences")

        // Tool schemas must have an object root.
        let badTool = tool("bad_tool", description: "Bad schema.", input: AirportInput.self, schema: .string()) { _, _ in
            Airport(city: "Nowhere")
        }
        let toolError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", tools: [badTool])
        }
        expectAIError(toolError, kind: .configuration, messageContains: "root .object")
        #expect(transport.requestCount == 0)

        // Structured output names are validated against OpenAI's format.
        let badNameOutput = Output.object(Recipe.self, name: "bad name!", schema: recipeSchema)
        let nameError = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", output: badNameOutput)
        }
        expectAIError(nameError, kind: .configuration, messageContains: "Structured output names")

        // Invalid sampling parameters fail loudly.
        let temperatureError = await captureError {
            _ = try await model.generate(ModelRequest(messages: [.user("Hi")], temperature: .nan))
        }
        expectAIError(temperatureError, kind: .configuration, messageContains: "temperature")
        let topPError = await captureError {
            _ = try await model.generate(ModelRequest(messages: [.user("Hi")], topP: 1.5))
        }
        expectAIError(topPError, kind: .configuration, messageContains: "topP")
        let tokenError = await captureError {
            _ = try await model.generate(ModelRequest(messages: [.user("Hi")], maxOutputTokens: 0))
        }
        expectAIError(tokenError, kind: .configuration, messageContains: "maxOutputTokens")

        // Empty messages and empty API keys fail before transport.
        let emptyMessages = await captureError {
            _ = try await model.generate(ModelRequest(messages: []))
        }
        expectAIError(emptyMessages, kind: .configuration, messageContains: "messages")

        let keyTransport = RecordingTransport(stubs: [])
        let keyless = makeProvider(transport: keyTransport, apiKey: "   ")
        let keyError = await captureError {
            _ = try await generateText(model: keyless.responses("gpt-4.1"), prompt: "Hi")
        }
        let aiKeyError = expectAIError(keyError, kind: .configuration, messageContains: "API key")
        #expect(aiKeyError?.providerID == "openai")
        #expect(aiKeyError?.modelID == "gpt-4.1")
        #expect(keyTransport.requestCount == 0)
        #expect(transport.requestCount == 0)
    }

    @Test func refusalIsMappedForTextAndStructuredOutput() async throws {
        let transport = RecordingTransport(stubs: [
            try .okFile("responses-refusal.json"),
            try .okFile("responses-refusal.json"),
        ])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let textResult = try await generateText(model: model, prompt: "Do something disallowed.")
        #expect(textResult.finishReason == .refusal)
        #expect(textResult.text == "I cannot help with that request.")

        let structuredError = await captureError {
            _ = try await generateText(model: model, prompt: "Do something disallowed.", output: recipeOutput())
        }
        expectAIError(structuredError, kind: .refusal)
        #expect(transport.requestCount == 2)
    }

    @Test func streamingRefusalEmitsTextAndThrowsForStructured() async throws {
        let transport = RecordingTransport(stubs: [
            try .sseFile("responses-refusal.sse", chunkSize: 10),
            try .sseFile("responses-refusal.sse"),
        ])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let events = try await collectRunEvents(streamText(model: model, prompt: "Do something disallowed."))
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["I cannot ", "help with that."])
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }.first)
        #expect(finish.finishReason == .refusal)
        #expect(finish.text == "I cannot help with that.")

        let structuredError = await captureError {
            let events = try await collectRunEvents(streamText(model: model, prompt: "Do something disallowed.", output: recipeOutput()))
            _ = events
        }
        expectAIError(structuredError, kind: .refusal)
    }

    @Test func incompleteResponsesMapFinishReasons() async throws {
        let cases: [(fixture: String, reason: FinishReason, text: String, usage: TokenUsage)] = [
            ("responses-incomplete-length.json", .length, "Partial answer", TokenUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15)),
            ("responses-incomplete-filter.json", .contentFilter, "Blocked", TokenUsage(inputTokens: 10, outputTokens: 2, totalTokens: 12)),
            ("responses-incomplete-unknown.json", .unknown("max_messages"), "", TokenUsage(inputTokens: 10, outputTokens: 0, totalTokens: 10)),
        ]
        for item in cases {
            let transport = RecordingTransport(stubs: [try .okFile(item.fixture)])
            let model = makeProvider(transport: transport).responses("gpt-4.1")
            let result = try await generateText(model: model, prompt: "Hi")
            #expect(result.finishReason == item.reason, "finish reason for \(item.fixture)")
            #expect(result.text == item.text, "text for \(item.fixture)")
            #expect(result.usage == item.usage, "usage for \(item.fixture)")
        }

        // Truncated structured output is an incomplete object.
        let structuredTransport = RecordingTransport(stubs: [try .okFile("responses-incomplete-length.json")])
        let structuredError = await captureError {
            _ = try await generateText(
                model: makeProvider(transport: structuredTransport).responses("gpt-4.1"),
                prompt: "Hi",
                output: recipeOutput()
            )
        }
        expectAIError(structuredError, kind: .incompleteObject)
    }

    @Test func streamingIncompleteResponseFinishesWithLength() async throws {
        let transport = RecordingTransport(stubs: [try .sseFile("responses-incomplete-length.sse", chunkSize: 12)])
        let model = makeProvider(transport: transport).responses("gpt-4.1")

        let events = try await collectRunEvents(streamText(model: model, prompt: "Hi"))
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta }
            return nil
        }
        #expect(deltas == ["Partial ", "answer"])
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }.first)
        #expect(finish.finishReason == .length)
        #expect(finish.text == "Partial answer")
        #expect(finish.usage == TokenUsage(inputTokens: 10, outputTokens: 5, totalTokens: 15))
    }

    @Test func failedResponsesAndStreamErrorsMapToTypedErrors() async throws {
        let failedTransport = RecordingTransport(stubs: [
            try .okFile("responses-failed.json", headers: HTTPHeaders(["x-request-id": "req_failed_1", "Content-Type": "application/json"])),
        ])
        let failedError = await captureError {
            _ = try await generateText(model: makeProvider(transport: failedTransport).responses("gpt-4.1"), prompt: "Hi")
        }
        let failedAI = expectAIError(failedError, kind: .providerRejected, messageContains: "server_error")
        #expect(failedAI?.providerID == "openai")
        #expect(failedAI?.modelID == "gpt-4.1")
        #expect(failedAI?.requestID == "req_failed_1")
        #expect(failedAI?.message.contains("Internal failure") != true)
        #expect(failedAI?.message.contains("The server had an error") != true)

        let streamFailedTransport = RecordingTransport(stubs: [
            .init(
                statusCode: 200,
                headers: HTTPHeaders(["Content-Type": "text/event-stream", "x-request-id": "req_stream_failed"]),
                body: try FixtureLoader.data("responses-failed.sse"),
                chunks: nil
            )
        ])
        let streamModel = makeProvider(transport: streamFailedTransport).responses("gpt-4.1")
        let streamFailed = await captureError {
            _ = try await collectModelEvents(streamModel.stream(ModelRequest(messages: [.user("Hi")])))
        }
        let streamAI = expectAIError(streamFailed, kind: .providerRejected, messageContains: "server_error")
        #expect(streamAI?.requestID == "req_stream_failed")

        let rateLimitTransport = RecordingTransport(stubs: [try .sseFile("responses-error.sse")])
        let rateModel = makeProvider(transport: rateLimitTransport).responses("gpt-4.1")
        let rateError = await captureError {
            _ = try await collectModelEvents(rateModel.stream(ModelRequest(messages: [.user("Hi")])))
        }
        let rateAI = expectAIError(rateError, kind: .providerStatus(429), messageContains: "rate_limit_exceeded")
        #expect(rateAI?.isRetryable == true)

        let incompleteStreamTransport = RecordingTransport(stubs: [try .sseFile("responses-missing-terminal.sse")])
        let incompleteModel = makeProvider(transport: incompleteStreamTransport).responses("gpt-4.1")
        let missingTerminal = await captureError {
            _ = try await collectRunEvents(streamText(model: incompleteModel, prompt: "Hi"))
        }
        expectAIError(missingTerminal, kind: .malformedProtocol, messageContains: "terminal")
    }

    @Test func malformedResponsesFailLoudly() async throws {
        let malformedCases: [(fixture: String, kind: AIError.Kind, path: String?)] = [
            ("responses-unknown-item.json", .malformedProtocol, "/output/0"),
            ("responses-bad-args.json", .malformedProtocol, "/output/0/arguments"),
        ]
        for item in malformedCases {
            let transport = RecordingTransport(stubs: [try .okFile(item.fixture)])
            let error = await captureError {
                _ = try await generateText(model: makeProvider(transport: transport).responses("gpt-4.1"), prompt: "Hi")
            }
            let aiError = expectAIError(error, kind: item.kind)
            #expect(aiError?.path == item.path, "path for \(item.fixture)")
        }

        // A completed response with an empty output array is valid.
        let emptyTransport = RecordingTransport(stubs: [.status(200, body: "{\"status\":\"completed\",\"output\":[]}")])
        let emptyResult = try await generateText(model: makeProvider(transport: emptyTransport).responses("gpt-4.1"), prompt: "Hi")
        #expect(emptyResult.text == "")
        #expect(emptyResult.finishReason == .stop)

        let inlineCases: [(body: String, path: String?)] = [
            ("{oops", nil),
            ("{}", "/status"),
            ("{\"status\":\"completed\",\"status\":\"completed\",\"output\":[]}", nil),
            ("{\"status\":\"completed\"}", "/output"),
            ("{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"input_image\"}]}]}", "/output/0/content/0"),
            ("{\"status\":\"completed\",\"output\":[{\"type\":\"function_call\",\"call_id\":\"\",\"name\":\"x\",\"arguments\":\"{}\"}]}", "/output/0/call_id"),
            ("{\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":\"many\"}}", "/usage/input_tokens"),
            ("{\"status\":\"incomplete\",\"output\":[],\"incomplete_details\":null}", "/incomplete_details/reason"),
            ("{\"status\":\"created\",\"output\":[]}", "/status"),
        ]
        for item in inlineCases {
            let transport = RecordingTransport(stubs: [.status(200, body: item.body)])
            let error = await captureError {
                _ = try await generateText(model: makeProvider(transport: transport).responses("gpt-4.1"), prompt: "Hi")
            }
            let aiError = expectAIError(error, kind: .malformedProtocol)
            #expect(aiError?.path == item.path, "path for body \(item.body)")
        }
    }

    @Test func malformedStreamsFailLoudly() async throws {
        let badJSON = RecordingTransport(stubs: [.sse("data: {oops}\n\n")])
        let badJSONError = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: badJSON).responses("gpt-4.1").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(badJSONError, kind: .malformedProtocol, messageContains: "not valid JSON")

        let truncated = RecordingTransport(stubs: [.sse("event: response.completed\ndata: {\"type\":")])
        let truncatedError = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: truncated).responses("gpt-4.1").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(truncatedError, kind: .malformedProtocol)

        let missingInTerminal = RecordingTransport(stubs: [try .sseFile("responses-tool-missing-in-terminal.sse")])
        let missingError = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: missingInTerminal).responses("gpt-4.1").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(missingError, kind: .malformedProtocol, messageContains: "missing or changed")

        let unknownDelta = RecordingTransport(stubs: [.sse("data: {\"type\":\"response.function_call_arguments.delta\",\"delta\":\"{\"}\n\ndata: [DONE]\n\n")])
        let unknownDeltaError = await captureError {
            _ = try await collectModelEvents(makeProvider(transport: unknownDelta).responses("gpt-4.1").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(unknownDeltaError, kind: .malformedProtocol, messageContains: "unknown output item")
    }

    @Test func httpErrorsMapAuthQuotaRateLimitAndStatus() async throws {
        let noRetry = AIRuntime(retry: .none)
        // 401 authentication
        let authTransport = RecordingTransport(stubs: [
            .status(
                401,
                body: try FixtureLoader.string("error-auth.json"),
                headers: HTTPHeaders(["Content-Type": "application/json", "x-request-id": "req_auth_1"])
            ),
        ])
        let authError = await captureError {
            _ = try await generateText(model: makeProvider(transport: authTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let authAI = expectAIError(authError, kind: .providerAuthentication, messageContains: "invalid_api_key")
        #expect(authAI?.providerID == "openai")
        #expect(authAI?.modelID == "gpt-4.1")
        #expect(authAI?.requestID == "req_auth_1")
        #expect(authAI?.isRetryable == false)
        #expect(authAI?.message.contains("sk-secret-key") != true)
        #expect(authAI?.message.contains("Incorrect API key provided") != true)

        // 429 rate limit with Retry-After
        let rateTransport = RecordingTransport(stubs: [
            .status(
                429,
                body: try FixtureLoader.string("error-rate-limit.json"),
                headers: HTTPHeaders(["Content-Type": "application/json", "retry-after": "2", "x-request-id": "req_rate_1"])
            ),
        ])
        let rateError = await captureError {
            _ = try await generateText(model: makeProvider(transport: rateTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let rateAI = expectAIError(rateError, kind: .providerStatus(429), messageContains: "rate_limit_exceeded")
        #expect(rateAI?.retryAfter == .seconds(2))
        #expect(rateAI?.isRetryable == true)
        #expect(rateAI?.statusCode == 429)
        #expect(rateAI?.requestID == "req_rate_1")

        // 429 rate limit with retry-after-ms
        let millisecondTransport = RecordingTransport(stubs: [
            .status(429, body: "", headers: HTTPHeaders(["retry-after-ms": "250"])),
        ])
        let millisecondError = await captureError {
            _ = try await generateText(model: makeProvider(transport: millisecondTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let millisecondAI = expectAIError(millisecondError, kind: .providerStatus(429))
        #expect(millisecondAI?.retryAfter == .milliseconds(250))

        // 429 quota exhaustion is not transient.
        let quotaTransport = RecordingTransport(stubs: [
            .status(429, body: try FixtureLoader.string("error-quota.json")),
        ])
        let quotaError = await captureError {
            _ = try await generateText(model: makeProvider(transport: quotaTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let quotaAI = expectAIError(quotaError, kind: .providerQuota, messageContains: "insufficient_quota")
        #expect(quotaAI?.isRetryable == false)

        // 400 bad request
        let badRequestTransport = RecordingTransport(stubs: [
            .status(400, body: try FixtureLoader.string("error-bad-request.json")),
        ])
        let badRequestError = await captureError {
            _ = try await generateText(model: makeProvider(transport: badRequestTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let badRequestAI = expectAIError(badRequestError, kind: .providerStatus(400), messageContains: "invalid_value")
        #expect(badRequestAI?.isRetryable == false)

        // 500 is retryable.
        let serverTransport = RecordingTransport(stubs: [.status(500, body: "")])
        let serverError = await captureError {
            _ = try await generateText(model: makeProvider(transport: serverTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry)
        }
        let serverAI = expectAIError(serverError, kind: .providerStatus(500))
        #expect(serverAI?.isRetryable == true)

        // Streaming non-success status maps the same way.
        let streamTransport = RecordingTransport(stubs: [.status(503, body: "unavailable")])
        let streamError = await captureError {
            let events = try await collectRunEvents(streamText(model: makeProvider(transport: streamTransport).responses("gpt-4.1"), prompt: "Hi", runtime: noRetry))
            _ = events
        }
        expectAIError(streamError, kind: .providerStatus(503))
    }

    @Test func retriesRateLimitsBeforeEventsAndHonorsRetryAfter() async throws {
        let transport = RecordingTransport(stubs: [
            .status(
                429,
                body: try FixtureLoader.string("error-rate-limit.json"),
                headers: HTTPHeaders(["Content-Type": "application/json", "retry-after-ms": "1"])
            ),
            try .okFile("responses-text.json"),
        ])
        let runtime = AIRuntime(retry: RetryPolicy(maxRetries: 1, initialDelay: .zero, maxDelay: .zero, jitter: .none))
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let result = try await generateText(model: model, prompt: "Why is the sky blue?", instructions: "Be concise.", runtime: runtime)
        #expect(result.text == "Rayleigh scattering makes shorter blue wavelengths scatter more.")
        #expect(transport.requestCount == 2)
        #expect(transport.requests[0].body == transport.requests[1].body)

        // Authentication errors are never retried.
        let authTransport = RecordingTransport(stubs: [
            .status(401, body: try FixtureLoader.string("error-auth.json")),
        ])
        let authError = await captureError {
            _ = try await generateText(model: makeProvider(transport: authTransport).responses("gpt-4.1"), prompt: "Hi")
        }
        expectAIError(authError, kind: .providerAuthentication)
        #expect(authTransport.requestCount == 1)

        // Streams retry a rate limit only before any event is exposed.
        let streamTransport = RecordingTransport(stubs: [
            .status(429, body: "", headers: HTTPHeaders(["retry-after-ms": "1"])),
            try .sseFile("responses-text.sse"),
        ])
        let events = try await collectRunEvents(streamText(
            model: makeProvider(transport: streamTransport).responses("gpt-4.1"),
            prompt: "Why is the sky blue?",
            instructions: "Be concise.",
            runtime: runtime
        ))
        #expect(streamTransport.requestCount == 2)
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }.first)
        #expect(finish.text == "Rayleigh scattering favors Café ☕ blue light.")
    }

    @Test func transportFailuresMapToTransportErrors() async throws {
        let transport = RecordingTransport(stubs: [
            .failure(URLError(.cannotConnectToHost)),
            .failure(AIError(kind: .transport, message: "socket closed")),
        ])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let first = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: AIRuntime(retry: .none))
        }
        let firstAI = expectAIError(first, kind: .transport)
        #expect(firstAI?.providerID == "openai")
        #expect(firstAI?.modelID == "gpt-4.1")

        let second = await captureError {
            _ = try await generateText(model: model, prompt: "Hi", runtime: AIRuntime(retry: .none))
        }
        let secondAI = expectAIError(second, kind: .transport, messageContains: "socket closed")
        #expect(secondAI?.providerID == "openai")
        #expect(secondAI?.modelID == "gpt-4.1")
        #expect(transport.requestCount == 2)
    }

    @Test func optionsAndProviderHeadersBuildRequest() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("responses-text.json")])
        let provider = makeProvider(
            transport: transport,
            organization: "org_test",
            project: "proj_test"
        )
        let model = provider.responses("gpt-4.1", options: OpenAIResponsesOptions(store: true, includeEncryptedReasoning: false))
        let step = try await model.generate(ModelRequest(
            messages: [.user("Hello")],
            temperature: 0.2,
            topP: 0.9,
            maxOutputTokens: 128
        ))
        #expect(step.text == "Rayleigh scattering makes shorter blue wavelengths scatter more.")
        try expectRequestMatchesGolden(try #require(transport.requests.first), "responses-params-request.json")
    }

    @Test func portableConversationSynthesizesInputItems() async throws {
        let transport = RecordingTransport(stubs: [try .okFile("responses-text.json")])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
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
        _ = try await generateText(model: model, conversation: conversation)
        try expectRequestMatchesGolden(try #require(transport.requests.first), "responses-portable-history-request.json")
    }

    @Test func sameModelContinuationReplaysRawItemsAndRejectsMismatches() async throws {
        let firstTransport = RecordingTransport(stubs: [try .okFile("responses-text.json"), try .okFile("responses-text.json")])
        let model = makeProvider(transport: firstTransport).responses("gpt-4.1")
        let first = try await generateText(model: model, prompt: "Why is the sky blue?", instructions: "Be concise.")

        let second = try await generateText(model: model, conversation: first.conversation.appending(.user("Follow up")))
        #expect(second.text == "Rayleigh scattering makes shorter blue wavelengths scatter more.")
        try expectRequestMatchesGolden(try #require(firstTransport.requests.dropFirst().first), "responses-second-turn-request.json")

        // A modified assistant turn no longer matches the continuation envelope.
        var tampered = first.conversation
        tampered.messages[1] = .assistant("Tampered answer")
        let tamperedTransport = RecordingTransport(stubs: [])
        let tamperedError = await captureError {
            _ = try await generateText(model: makeProvider(transport: tamperedTransport).responses("gpt-4.1"), conversation: tampered)
        }
        expectAIError(tamperedError, kind: .configuration, messageContains: "continuation")
        #expect(tamperedTransport.requestCount == 0)

        // Malformed payloads fail before transport.
        let malformed = Conversation(
            messages: [.user("Hi"), .assistant("Hello")],
            continuation: ModelContinuation(
                formatVersion: 1,
                providerID: "openai",
                modelID: "gpt-4.1",
                payload: .object(["kind": .string("responses")])
            )
        )
        let malformedTransport = RecordingTransport(stubs: [])
        let malformedError = await captureError {
            _ = try await generateText(model: makeProvider(transport: malformedTransport).responses("gpt-4.1"), conversation: malformed)
        }
        expectAIError(malformedError, kind: .configuration)
        #expect(malformedTransport.requestCount == 0)

        // An unsupported envelope version fails loudly.
        let versioned = Conversation(
            messages: [.user("Hi"), .assistant("Hello")],
            continuation: ModelContinuation(
                formatVersion: 2,
                providerID: "openai",
                modelID: "gpt-4.1",
                payload: .object(["kind": .string("responses"), "version": .number(2), "anchor": .number(1), "items": .array([])])
            )
        )
        let versionTransport = RecordingTransport(stubs: [])
        let versionError = await captureError {
            _ = try await generateText(model: makeProvider(transport: versionTransport).responses("gpt-4.1"), conversation: versioned)
        }
        expectAIError(versionError, kind: .configuration, messageContains: "version")
        #expect(versionTransport.requestCount == 0)
    }

    @Test func streamingToolLoopReplaysStreamedItemsAndRunsTool() async throws {
        let transport = RecordingTransport(stubs: [
            try .sseFile("responses-tool-call.sse", chunkSize: 19),
            try .sseFile("responses-text.sse"),
        ])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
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
        let toolResults = events.compactMap { event -> ToolResult? in
            if case .toolResult(let result) = event { return result }
            return nil
        }
        #expect(toolResults == [ToolResult(callID: "call_airport_1", toolName: "lookup_airport", outcome: .success(.object(["city": .string("San Francisco")])))])
        let finish = try #require(events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let result) = event { return result }
            return nil
        }.first)
        #expect(finish.text == "Rayleigh scattering favors Café ☕ blue light.")
        #expect(finish.finishReason == .stop)
        #expect(finish.steps.count == 2)
        #expect(transport.requestCount == 2)

        let secondRequest = try #require(transport.requests.dropFirst().first)
        let secondBody = try JSONValue(parsing: try #require(secondRequest.body))
        let input = try #require(secondBody["input"]?.arrayValue)
        #expect(input.count == 5)
        #expect(input[0] == .object(["role": .string("user"), "content": .string("Which city does SFO serve?")]))
        #expect(input[1]["type"] == .string("reasoning"))
        #expect(input[1]["encrypted_content"] == .string("enc_reasoning_blob_stream_1"))
        #expect(input[2]["type"] == .string("message"))
        #expect(input[3]["type"] == .string("function_call"))
        #expect(input[3]["call_id"] == .string("call_airport_1"))
        #expect(input[4] == .object([
            "type": .string("function_call_output"),
            "call_id": .string("call_airport_1"),
            "output": .string("{\"city\":\"San Francisco\"}"),
        ]))
    }

    @Test func cancellingAStreamCancelsTheTransport() async throws {
        let transport = HangingStreamTransport()
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let stream = streamText(model: model, prompt: "Hi")
        let consumer = Task { () -> String in
            do {
                for try await _ in stream {
                    // Wait for the first event; none arrive on the hanging transport.
                }
                return "finished"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "error"
            }
        }
        var startedIterator = transport.started.makeAsyncIterator()
        _ = await startedIterator.next()
        consumer.cancel()
        let outcome = await consumer.value
        #expect(outcome == "cancelled")
        var terminatedIterator = transport.terminated.makeAsyncIterator()
        _ = await terminatedIterator.next()
    }

    @Test func invalidMessagePartPlacementFailsBeforeTransport() async throws {
        let transport = RecordingTransport(stubs: [])
        let model = makeProvider(transport: transport).responses("gpt-4.1")
        let badConversation = Conversation(messages: [
            .user(parts: [.toolCall(ToolCall(callID: "call_1", name: "lookup_airport", arguments: .object([:])))])
        ])
        let error = await captureError {
            _ = try await generateText(model: model, conversation: badConversation)
        }
        expectAIError(error, kind: .configuration, messageContains: "assistant message")
        #expect(transport.requestCount == 0)
    }

    @Test func strictLoweringCarriesDescriptionsAndDateTimeFormat() throws {
        let schema: Schema = .object([
            "due": .required(.string(format: .dateTime).describe("When it is due.")),
            "note": .optional(.string().describe("Optional note.")),
        ]).describe("A task.")
        let lowered = try lowerOpenAIStrictSchema(
            schema,
            context: OpenAIProtocolContext(providerID: "openai", modelID: "gpt-4.1")
        )
        #expect(lowered["description"] == .string("A task."))
        let due = try #require(lowered["properties"]?["due"]?.objectValue)
        #expect(due["type"] == .string("string"))
        #expect(due["format"] == .string("date-time"))
        #expect(due["description"] == .string("When it is due."))
        let note = try #require(lowered["properties"]?["note"]?.objectValue)
        #expect(note["description"] == .string("Optional note."))
        #expect(note["anyOf"] == .array([
            .object(["type": .string("string")]),
            .object(["type": .string("null")]),
        ]))
        #expect(lowered["required"] == .array([.string("due"), .string("note")]))
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&storage)
        lock.unlock()
    }
}