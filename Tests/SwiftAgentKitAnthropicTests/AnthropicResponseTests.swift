import Foundation
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitAnthropic

private final class SequencedResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [HTTPResponse]

    init(_ responses: [HTTPResponse]) {
        self.responses = responses
    }

    func next() -> HTTPResponse {
        lock.lock()
        defer { lock.unlock() }
        guard !responses.isEmpty else {
            return HTTPResponse(statusCode: 500, headers: HTTPHeaders(), body: Data())
        }
        return responses.removeFirst()
    }
}

@Suite("Anthropic response decoding and errors")
struct AnthropicResponseTests {
    @Test("Text response decodes text, finish reason and disjoint usage counters")
    func textResponse() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let step = try await model.generate(ModelRequest(messages: [.user("Hello, Claude")]))

        #expect(step.parts == [.text("The sky is blue because of Rayleigh scattering.")])
        #expect(step.text == "The sky is blue because of Rayleigh scattering.")
        #expect(step.finishReason == .stop)
        #expect(step.usage == TokenUsage(
            inputTokens: 35,
            outputTokens: 7,
            totalTokens: nil,
            cachedInputTokens: 10,
            reasoningTokens: nil
        ))
        #expect(step.continuation == nil)
    }

    @Test("Tool use response decodes ordered text and tool call parts")
    func toolUseResponse() async throws {
        let transport = try MockTransport.sendFixture("response_tool_use.json")
        let model = makeModel(transport: transport)
        let step = try await model.generate(ModelRequest(
            messages: [.user("Check SFO")],
            tools: [ToolDescriptor(name: "lookup_airport", description: "Lookup.", schema: .object(["code": .required(.string())]))]
        ))

        #expect(step.finishReason == .toolCalls)
        #expect(step.parts.count == 2)
        #expect(step.parts[0] == .text("Let me check."))
        #expect(step.parts[1] == .toolCall(ToolCall(
            callID: "toolu_01",
            name: "lookup_airport",
            arguments: .object(["code": .string("SFO")])
        )))
        #expect(step.usage == TokenUsage(inputTokens: 30, outputTokens: 12))
        #expect(step.continuation == nil)
    }

    @Test("Thinking response preserves signed blocks in a continuation without exposing them in descriptions")
    func thinkingResponse() async throws {
        let transport = try MockTransport.sendFixture("response_thinking.json")
        let model = makeModel(transport: transport)
        let step = try await model.generate(ModelRequest(messages: [.user("What is 6*7?")]))

        #expect(step.finishReason == .toolCalls)
        #expect(step.parts == [.toolCall(ToolCall(
            callID: "toolu_think_1",
            name: "multiply",
            arguments: .object(["a": .number(6), "b": .number(7)])
        ))])
        #expect(step.usage == TokenUsage(
            inputTokens: 40,
            outputTokens: 18,
            totalTokens: nil,
            cachedInputTokens: nil,
            reasoningTokens: 12
        ))
        let continuation = try #require(step.continuation)
        #expect(continuation.providerID == "anthropic")
        #expect(continuation.modelID == "claude-sonnet-4-5")
        #expect(continuation.formatVersion == 1)
        #expect(continuation.payload == (try Fixture.json("response_thinking_continuation.json")))
        #expect(continuation.description.contains("sig_abc123") == false)
        #expect(continuation.description.contains("opaque_blob_xyz") == false)
        #expect(String(reflecting: continuation).contains("sig_abc123") == false)
    }

    @Test("Refusal stop reason maps to refusal")
    func refusalResponse() async throws {
        let transport = try MockTransport.sendFixture("response_refusal.json")
        let step = try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
        #expect(step.finishReason == .refusal)
        #expect(step.text == "I cannot help with that.")
    }

    @Test("All documented stop reasons map to portable finish reasons")
    func stopReasonMatrix() async throws {
        let textContent: JSONValue = .array([
            .object(["type": .string("text"), "text": .string("Answer.")]),
        ])
        let toolContent: JSONValue = .array([
            .object(["type": .string("tool_use"), "id": .string("call_1"), "name": .string("t"), "input": .object([:])]),
        ])
        let cases: [(raw: String, content: JSONValue, expected: FinishReason)] = [
            ("end_turn", textContent, .stop),
            ("stop_sequence", textContent, .stop),
            ("max_tokens", textContent, .length),
            ("model_context_window_exceeded", textContent, .length),
            ("refusal", textContent, .refusal),
            ("tool_use", toolContent, .toolCalls),
            ("pause_turn", textContent, .unknown("pause_turn")),
            ("future_reason", textContent, .unknown("future_reason")),
        ]
        for testCase in cases {
            let data = try encodedResponse(stopReason: testCase.raw, content: testCase.content)
            let transport = MockTransport(onSend: { _ in
                HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: data)
            })
            let step = try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
            #expect(step.finishReason == testCase.expected)
        }

        let noCalls = try encodedResponse(stopReason: "tool_use", content: textContent)
        let transport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: noCalls)
        })
        let error = await captureAIError {
            try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(error?.kind == .malformedProtocol)
        #expect(error?.path == "/stop_reason")
    }

    @Test("Malformed response payloads fail with protocol errors and provider context")
    func malformedResponses() async throws {
        let header = HTTPHeaders(["request-id": "req_bad"])
        let cases: [(fixture: String, path: String?)] = [
            ("response_missing_stop_reason.json", "/stop_reason"),
            ("response_duplicate_tool_ids.json", "/content/1/id"),
            ("response_unknown_block.json", "/content/0"),
        ]
        for testCase in cases {
            let transport = MockTransport(onSend: { _ in
                HTTPResponse(statusCode: 200, headers: header, body: try Fixture.data(testCase.fixture))
            })
            let error = await captureAIError {
                try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
            }
            let aiError = try #require(error)
            #expect(aiError.kind == .malformedProtocol)
            #expect(aiError.path == testCase.path)
            #expect(aiError.providerID == "anthropic")
            #expect(aiError.modelID == "claude-sonnet-4-5")
            #expect(aiError.requestID == "req_bad")
        }

        let invalidJSON = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: Data("not json".utf8))
        })
        let jsonError = await captureAIError {
            try await makeModel(transport: invalidJSON).generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(jsonError?.kind == .malformedProtocol)

        let wrongRole = try JSONValue.object([
            "id": .string("msg_1"),
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([]),
            "stop_reason": .string("end_turn"),
            "usage": .object(["input_tokens": .number(1), "output_tokens": .number(1)]),
        ]).encodedData()
        let wrongRoleTransport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: wrongRole)
        })
        let roleError = await captureAIError {
            try await makeModel(transport: wrongRoleTransport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(roleError?.kind == .malformedProtocol)

        let missingUsage = try JSONValue.object([
            "id": .string("msg_1"),
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([]),
            "stop_reason": .string("end_turn"),
        ]).encodedData()
        let missingUsageTransport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: missingUsage)
        })
        let usageError = await captureAIError {
            try await makeModel(transport: missingUsageTransport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(usageError?.kind == .malformedProtocol)
        #expect(usageError?.path == "/usage")

        let negativeUsage = try JSONValue.object([
            "id": .string("msg_1"),
            "type": .string("message"),
            "role": .string("assistant"),
            "content": .array([]),
            "stop_reason": .string("end_turn"),
            "usage": .object(["input_tokens": .number(-1), "output_tokens": .number(1)]),
        ]).encodedData()
        let negativeTransport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: negativeUsage)
        })
        let negativeError = await captureAIError {
            try await makeModel(transport: negativeTransport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(negativeError?.kind == .malformedProtocol)
    }

    @Test("HTTP errors map to typed, redacted errors with request IDs and retry hints")
    func httpErrorMapping() async throws {
        struct ErrorCase {
            let fixture: String
            let status: Int
            let requestID: String
            let retryAfter: String?
            let expectedKind: AIError.Kind
            let retryable: Bool
            let expectedRetryAfter: Duration?
            let canary: String
            let messageFragment: String
        }
        let cases: [ErrorCase] = [
            ErrorCase(
                fixture: "error_400.json", status: 400, requestID: "req_400", retryAfter: nil,
                expectedKind: .providerStatus(400), retryable: false, expectedRetryAfter: nil,
                canary: "CANARY_PROMPT_TEXT", messageFragment: "invalid_request_error"
            ),
            ErrorCase(
                fixture: "error_401.json", status: 401, requestID: "req_401", retryAfter: nil,
                expectedKind: .providerAuthentication, retryable: false, expectedRetryAfter: nil,
                canary: "CANARY_SECRET_KEY", messageFragment: "API key"
            ),
            ErrorCase(
                fixture: "error_429.json", status: 429, requestID: "req_429", retryAfter: "7",
                expectedKind: .providerStatus(429), retryable: true, expectedRetryAfter: .seconds(7),
                canary: "per-minute", messageFragment: "rate limit"
            ),
            ErrorCase(
                fixture: "error_529.json", status: 529, requestID: "req_529", retryAfter: "2",
                expectedKind: .providerStatus(529), retryable: true, expectedRetryAfter: .seconds(2),
                canary: "CANARY_RAW_BODY", messageFragment: "overloaded"
            ),
            ErrorCase(
                fixture: "error_billing.json", status: 400, requestID: "req_billing", retryAfter: nil,
                expectedKind: .providerQuota, retryable: false, expectedRetryAfter: nil,
                canary: "credit balance", messageFragment: "billing"
            ),
        ]
        for testCase in cases {
            var headers = HTTPHeaders()
            headers["request-id"] = testCase.requestID
            if let retryAfter = testCase.retryAfter {
                headers["retry-after"] = retryAfter
            }
            let responseHeaders = headers
            let transport = MockTransport(onSend: { _ in
                HTTPResponse(statusCode: testCase.status, headers: responseHeaders, body: try Fixture.data(testCase.fixture))
            })
            let error = await captureAIError {
                try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
            }
            let aiError = try #require(error)
            let expectedStatus: Int?
            if case .providerStatus = testCase.expectedKind {
                expectedStatus = testCase.status
            } else {
                expectedStatus = nil
            }
            #expect(aiError.kind == testCase.expectedKind)
            #expect(aiError.statusCode == expectedStatus)
            #expect(aiError.providerID == "anthropic")
            #expect(aiError.modelID == "claude-sonnet-4-5")
            #expect(aiError.requestID == testCase.requestID)
            #expect(aiError.isRetryable == testCase.retryable)
            #expect(aiError.retryAfter == testCase.expectedRetryAfter)
            #expect(aiError.message.contains(testCase.messageFragment))
            #expect(aiError.message.contains(testCase.canary) == false)
            #expect(aiError.description.contains(testCase.canary) == false)
        }

        let plainTransport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 503, headers: HTTPHeaders(), body: Data())
        })
        let plainError = await captureAIError {
            try await makeModel(transport: plainTransport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        let plain = try #require(plainError)
        #expect(plain.kind == .providerStatus(503))
        #expect(plain.isRetryable)
    }

    @Test("Transport failures keep typed errors and add provider context")
    func transportFailureContext() async throws {
        let transport = MockTransport(onSend: { _ in
            throw AIError(kind: .transport, message: "Connection lost.")
        })
        let error = await captureAIError {
            try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        let aiError = try #require(error)
        #expect(aiError.kind == .transport)
        #expect(aiError.providerID == "anthropic")
        #expect(aiError.modelID == "claude-sonnet-4-5")
        #expect(aiError.message == "Connection lost.")
        #expect(aiError.isRetryable)

        struct UnknownFailure: Error, LocalizedError {
            var errorDescription: String? { "CANARY_LOCALIZED_DESCRIPTION" }
        }
        let unknownTransport = MockTransport(onSend: { _ in throw UnknownFailure() })
        let unknownError = await captureAIError {
            try await makeModel(transport: unknownTransport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        let unknown = try #require(unknownError)
        #expect(unknown.kind == .transport)
        #expect(unknown.message.contains("CANARY_LOCALIZED_DESCRIPTION") == false)
        #expect(unknown.providerID == "anthropic")
    }

    @Test("Non-success streaming HTTP responses map errors with request ID and retry hint")
    func streamingHTTPError() async throws {
        var headers = HTTPHeaders()
        headers["request-id"] = "req_stream_429"
        headers["retry-after"] = "3"
        let transport = MockTransport.stream(try makeStreamResponse(
            fixture: "error_429.json",
            statusCode: 429,
            headers: headers
        ))
        let model = makeModel(transport: transport)
        let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        #expect(events.isEmpty)
        let aiError = try #require(error)
        #expect(aiError.kind == .providerStatus(429))
        #expect(aiError.requestID == "req_stream_429")
        #expect(aiError.retryAfter == .seconds(3))
        #expect(aiError.providerID == "anthropic")
        #expect(aiError.modelID == "claude-sonnet-4-5")
    }

    @Test("generateText runs end to end with the Anthropic model handle")
    func generateTextIntegration() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let result = try await generateText(
            model: model,
            prompt: "Hello, Claude",
            runtime: AIRuntime(retry: .none)
        )
        #expect(result.text == "The sky is blue because of Rayleigh scattering.")
        #expect(result.finishReason == .stop)
        #expect(result.usage.inputTokens == 35)
        #expect(result.usage.outputTokens == 7)
        #expect(result.steps.count == 1)
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_basic.json")
        #expect(actual == expected)
    }

    @Test("generateText with typed output validates structured recipe output")
    func generateStructuredIntegration() async throws {
        struct RecipeMeta: Codable, Sendable, Equatable {
            let published: Bool
        }
        struct Recipe: Codable, Sendable, Equatable {
            let title: String
            let tags: [String]
            let difficulty: String?
            let meta: RecipeMeta
        }
        let schema: Schema = .object([
            "title": .required(.string()),
            "tags": .required(.array(of: .string(), minItems: 1)),
            "difficulty": .optional(.nullable(.string(allowed: ["easy", "hard"]))),
            "meta": .required(.object(["published": .required(.boolean)])),
        ])
        let transport = try MockTransport.sendFixture("response_structured_recipe.json")
        let model = makeModel(transport: transport)
        let result = try await generateText(
            model: model,
            prompt: "Make a recipe.",
            output: Output.object(Recipe.self, name: "recipe", schema: schema),
            runtime: AIRuntime(retry: .none)
        )
        #expect(result.output == Recipe(
            title: "Pancakes",
            tags: ["pancakes"],
            difficulty: "easy",
            meta: RecipeMeta(published: true)
        ))
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_structured.json")
        #expect(actual == expected)
    }

    @Test("streamText normalizes provider deltas and usage end to end")
    func streamTextIntegration() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse", chunkSize: 3))
        let model = makeModel(transport: transport)
        var deltas: [String] = []
        var finalResult: GenerationResult<String>?
        for try await event in streamText(
            model: model,
            prompt: "Hello, Claude",
            runtime: AIRuntime(retry: .none)
        ) {
            switch event {
            case .textDelta(let delta):
                deltas.append(delta)
            case .finish(let result):
                finalResult = result
            default:
                break
            }
        }
        #expect(deltas == ["Héllo", " 🌤", " world"])
        let result = try #require(finalResult)
        #expect(result.text == "Héllo 🌤 world")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(
            inputTokens: 18,
            outputTokens: 10,
            totalTokens: nil,
            cachedInputTokens: 4,
            reasoningTokens: nil
        ))
        #expect(transport.requests.count == 1)
    }

    @Test("ToolLoopAgent completes a tool round trip through Anthropic tool_use and tool_result blocks")
    func toolLoopIntegration() async throws {
        let queue = SequencedResponses([
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: try Fixture.data("response_tool_use.json")),
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: try Fixture.data("response_text.json")),
        ])
        let transport = MockTransport(onSend: { _ in queue.next() })
        let model = makeModel(transport: transport)
        struct AirportInput: Codable, Sendable {
            let code: String
        }
        struct Airport: Codable, Sendable {
            let city: String
        }
        let lookup = tool(
            "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
        ) { input, _ in
            Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
        }
        let agent = try ToolLoopAgent(model: model, tools: [lookup], runtime: AIRuntime(retry: .none))
        let result = try await agent.generate(prompt: "Check SFO")
        #expect(result.text == "The sky is blue because of Rayleigh scattering.")
        #expect(transport.requests.count == 2)

        let secondBody = try transport.bodyJSON(at: 1)
        let messages = try #require(secondBody["messages"]?.arrayValue)
        #expect(messages.count == 3)
        #expect(messages[1]["role"] == .string("assistant"))
        let assistantContent = try #require(messages[1]["content"]?.arrayValue)
        #expect(assistantContent.count == 2)
        #expect(assistantContent[1]["type"] == .string("tool_use"))
        #expect(messages[2]["role"] == .string("user"))
        #expect(messages[2]["content"] == .array([
            .object([
                "type": .string("tool_result"),
                "tool_use_id": .string("toolu_01"),
                "content": .string("{\"city\":\"San Francisco\"}"),
            ]),
        ]))
        let tools = try #require(secondBody["tools"]?.arrayValue)
        #expect(tools.count == 1)
        #expect(tools[0]["strict"] == .bool(true))
    }

    private func encodedResponse(stopReason: String, content: JSONValue) throws -> Data {
        try JSONValue.object([
            "id": .string("msg_test"),
            "type": .string("message"),
            "role": .string("assistant"),
            "model": .string("claude-sonnet-4-5"),
            "content": content,
            "stop_reason": .string(stopReason),
            "stop_sequence": .null,
            "usage": .object([
                "input_tokens": .number(1),
                "output_tokens": .number(2),
            ]),
        ]).encodedData()
    }
    @Test("Retry-After parsing discards huge non-finite and negative hints without trapping")
    func retryAfterEdgeCases() async throws {
        let valid = HTTPHeaders(["retry-after": "7"])
        #expect(AnthropicErrors.retryAfter(from: valid) == .seconds(7))
        let fractional = HTTPHeaders(["retry-after": "0.0015"])
        #expect(AnthropicErrors.retryAfter(from: fractional) == .milliseconds(2))
        let zero = HTTPHeaders(["retry-after": "0"])
        #expect(AnthropicErrors.retryAfter(from: zero) == .zero)
        for raw in [
            "1e30",
            "1e308",
            "10000000000000000",
            "9223372036854776",
            "NaN",
            "nan",
            "Infinity",
            "inf",
            "-5",
            "-0.001",
            "not-a-number",
            "",
        ] {
            #expect(AnthropicErrors.retryAfter(from: HTTPHeaders(["retry-after": raw])) == nil, "Expected nil for \(raw)")
        }
        // Provider errors surface the discarded hint as nil rather than trapping.
        let transport = MockTransport(onSend: { _ in
            HTTPResponse(
                statusCode: 429,
                headers: HTTPHeaders(["retry-after": "1e30"]),
                body: Data()
            )
        })
        let error = await captureAIError {
            try await makeModel(transport: transport).generate(ModelRequest(messages: [.user("Hi")]))
        }
        let aiError = try #require(error)
        #expect(aiError.kind == .providerStatus(429))
        #expect(aiError.retryAfter == nil)
    }

}
