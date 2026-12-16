import Foundation
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitAnthropic

@Suite("Anthropic request encoding")
struct AnthropicRequestTests {
    @Test("Basic text request matches golden fixture and headers")
    func basicRequestShape() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let step = try await model.generate(ModelRequest(messages: [.user("Hello, Claude")]))
        #expect(step.text == "The sky is blue because of Rayleigh scattering.")

        let requests = transport.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.headers["x-api-key"] == "test-key")
        #expect(request.headers["anthropic-version"] == "2023-06-01")
        #expect(request.headers["content-type"] == "application/json")
        #expect(request.headers["accept"] == "application/json")
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_basic.json")
        #expect(actual == expected)
    }

    @Test("Streaming request sets stream true and event-stream accept header")
    func streamingRequestShape() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse"))
        let model = makeModel(transport: transport)
        _ = try await collectEvents(model.stream(ModelRequest(messages: [.user("Hello, Claude")])))

        let request = try #require(transport.requests.first)
        #expect(request.headers["accept"] == "text/event-stream")
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_stream.json")
        #expect(actual == expected)
    }

    @Test("System prompt, sampling settings, limits and stop sequences map to wire fields")
    func systemAndParameters() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let request = ModelRequest(
            messages: [.user("Hi"), .assistant("Hello"), .user("Again")],
            instructions: "You are terse.",
            temperature: 0.2,
            topP: 0.9,
            maxOutputTokens: 512,
            stopSequences: ["STOP", "END"]
        )
        _ = try await model.generate(request)
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_system_params.json")
        #expect(actual == expected)
    }

    @Test("Provider default max_tokens is used when the request omits one")
    func defaultMaxTokens() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport, maxOutputTokens: 2048)
        _ = try await model.generate(ModelRequest(messages: [.user("Hello, Claude")]))
        let body = try transport.bodyJSON()
        #expect(body["max_tokens"]?.integerValue == 2048)
    }

    @Test("Tool definitions, strict lowering, tool calls and tool results match golden fixture")
    func toolsAndToolResults() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let tools = [
            ToolDescriptor(
                name: "lookup_airport",
                description: "Look up the city for SFO or JFK.",
                schema: .object([
                    "code": .required(.string(allowed: ["SFO", "JFK"])),
                ])
            ),
            ToolDescriptor(
                name: "bounded_count",
                description: "Count with a bound.",
                schema: .object([
                    "limit": .optional(.integer(minimum: 1, maximum: 10)),
                ])
            ),
        ]
        let success = ToolResult(
            callID: "toolu_01",
            toolName: "lookup_airport",
            outcome: .success(.object(["city": .string("San Francisco")]))
        )
        let failure = ToolResult(
            callID: "toolu_02",
            toolName: "lookup_airport",
            outcome: .failure(ToolFailure(code: .unknownTool, message: "Tool 'lookup_airport' failed."))
        )
        let request = ModelRequest(
            messages: [
                .user("Check SFO then count."),
                .assistant(parts: [
                    .text("Checking."),
                    .toolCall(ToolCall(callID: "toolu_01", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
                ]),
                .user(toolResults: [success, failure]),
            ],
            tools: tools
        )
        _ = try await model.generate(request)
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_tools.json")
        #expect(actual == expected)
    }

    @Test("strictTools false sends advisory schemas without strict flags")
    func strictToolsDisabled() async throws {
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport, strictTools: false)
        let request = ModelRequest(
            messages: [.user("Hi")],
            tools: [
                ToolDescriptor(
                    name: "lookup_airport",
                    description: "Look up the city for SFO or JFK.",
                    schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
                ),
            ]
        )
        _ = try await model.generate(request)
        let body = try transport.bodyJSON()
        let tool = try #require(body["tools"]?.arrayValue?.first)
        #expect(tool["strict"] == nil)
        #expect(tool["input_schema"]?["properties"]?["code"]?["enum"] == .array([.string("SFO"), .string("JFK")]))
    }

    @Test("Strict tool budget falls back to advisory schema beyond 24 optional properties")
    func strictToolBudgetFallback() async throws {
        var properties: [String: SchemaProperty] = [:]
        for index in 0..<25 {
            properties["field\(index)"] = .optional(.string())
        }
        let transport = try MockTransport.sendFixture("response_text.json")
        let model = makeModel(transport: transport)
        let request = ModelRequest(
            messages: [.user("Hi")],
            tools: [ToolDescriptor(name: "wide", description: "Wide tool.", schema: .object(properties))]
        )
        _ = try await model.generate(request)
        let body = try transport.bodyJSON()
        let tool = try #require(body["tools"]?.arrayValue?.first)
        #expect(tool["strict"] == nil)
        #expect(tool["input_schema"]?["properties"]?.objectValue?.count == 25)
        #expect(tool["input_schema"]?["additionalProperties"] == .bool(false))
    }

    @Test("Structured output request uses output_config json_schema with lowered schema")
    func structuredOutputRequest() async throws {
        let transport = try MockTransport.sendFixture("response_structured_recipe.json")
        let model = makeModel(transport: transport)
        let schema: Schema = .object([
            "title": .required(.string()),
            "tags": .required(.array(of: .string(), minItems: 1)),
            "difficulty": .optional(.nullable(.string(allowed: ["easy", "hard"]))),
            "meta": .required(.object(["published": .required(.boolean)])),
        ])
        let request = ModelRequest(
            messages: [.user("Make a recipe.")],
            output: .structured(name: "recipe", schema: schema)
        )
        let step = try await model.generate(request)
        #expect(step.text.contains("Pancakes"))
        let actual = try transport.bodyJSON()
        let expected = try Fixture.json("request_structured.json")
        #expect(actual == expected)
    }

    @Test("Unsupported strict schema keywords fail before transport with path and keyword")
    func structuredOutputUnsupportedKeywords() async throws {
        let cases: [(schema: Schema, path: String, keyword: String)] = [
            (.object(["count": .required(.integer(minimum: 1))]), "/properties/count", "minimum"),
            (.object(["count": .required(.integer(maximum: 9))]), "/properties/count", "maximum"),
            (.object(["ratio": .required(.number(minimum: 0, maximum: 1))]), "/properties/ratio", "minimum"),
            (.object(["name": .required(.string(minLength: 1))]), "/properties/name", "minLength"),
            (.object(["name": .required(.string(maxLength: 20))]), "/properties/name", "maxLength"),
            (.object(["tags": .required(.array(of: .string(), maxItems: 5))]), "/properties/tags", "maxItems"),
            (.object(["tags": .required(.array(of: .string(), minItems: 2))]), "/properties/tags", "minItems"),
            (.string(minLength: 1), "/", "minLength"),
        ]
        for testCase in cases {
            let transport = MockTransport()
            let model = makeModel(transport: transport)
            let error = await captureAIError {
                try await model.generate(ModelRequest(
                    messages: [.user("Hi")],
                    output: .structured(name: "value", schema: testCase.schema)
                ))
            }
            let aiError = try #require(error)
            #expect(aiError.kind == .unsupportedCapability)
            #expect(aiError.path == testCase.path)
            #expect(aiError.message.contains(testCase.keyword))
            #expect(aiError.providerID == "anthropic")
            #expect(aiError.modelID == "claude-sonnet-4-5")
            #expect(transport.requests.isEmpty)
        }
    }

    @Test("Structured output exceeding optional and nullable limits fails before transport")
    func structuredOutputBudgetLimits() async throws {
        var optionalProperties: [String: SchemaProperty] = [:]
        for index in 0..<25 {
            optionalProperties["field\(index)"] = .optional(.string())
        }
        let optionalError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "value", schema: .object(optionalProperties))
            ))
        }
        let optionalAIError = try #require(optionalError)
        #expect(optionalAIError.kind == .unsupportedCapability)
        #expect(optionalAIError.message.contains("24"))

        var nullableProperties: [String: SchemaProperty] = [:]
        for index in 0..<17 {
            nullableProperties["field\(index)"] = .required(.nullable(.string()))
        }
        let nullableError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "value", schema: .object(nullableProperties))
            ))
        }
        let nullableAIError = try #require(nullableError)
        #expect(nullableAIError.kind == .unsupportedCapability)
        #expect(nullableAIError.message.contains("16"))
    }

    @Test("Thinking blocks in a continuation replay on the last assistant message")
    func thinkingReplayGolden() async throws {
        let thinkingTransport = try MockTransport.sendFixture("response_thinking.json")
        let step = try await makeModel(transport: thinkingTransport).generate(
            ModelRequest(messages: [.user("What is 6*7?")])
        )
        let continuation = try #require(step.continuation)
        let toolCall = ToolCall(
            callID: "toolu_think_1",
            name: "multiply",
            arguments: .object(["a": .number(6), "b": .number(7)])
        )
        let result = ToolResult(
            callID: "toolu_think_1",
            toolName: "multiply",
            outcome: .success(.object(["answer": .number(42)]))
        )
        let replayTransport = try MockTransport.sendFixture("response_text.json")
        let replayModel = makeModel(transport: replayTransport)
        let replayRequest = ModelRequest(
            messages: [
                .user("What is 6*7?"),
                .assistant(toolCalls: [toolCall]),
                .user(toolResults: [result]),
            ],
            continuation: continuation,
            tools: [
                ToolDescriptor(
                    name: "multiply",
                    description: "Multiply two integers.",
                    schema: .object([
                        "a": .required(.integer()),
                        "b": .required(.integer()),
                    ])
                ),
            ]
        )
        _ = try await replayModel.generate(replayRequest)
        let actual = try replayTransport.bodyJSON()
        let expected = try Fixture.json("request_thinking_replay.json")
        #expect(actual == expected)

        let laterTransport = try MockTransport.sendFixture("response_text.json")
        let laterModel = makeModel(transport: laterTransport)
        let laterRequest = ModelRequest(
            messages: [
                .user("First question."),
                .assistant("First answer."),
                .user("What is 6*7?"),
                .assistant(toolCalls: [toolCall]),
                .user(toolResults: [result]),
            ],
            continuation: continuation,
            tools: replayRequest.tools
        )
        _ = try await laterModel.generate(laterRequest)
        let laterBody = try laterTransport.bodyJSON()
        let messages = try #require(laterBody["messages"]?.arrayValue)
        #expect(messages.count == 5)
        #expect(messages[1]["content"] == .array([.object(["type": .string("text"), "text": .string("First answer.")])]))
        let replayedContent = try #require(messages[3]["content"]?.arrayValue)
        #expect(replayedContent.count == 3)
        #expect(replayedContent[0]["type"] == .string("thinking"))
        #expect(replayedContent[0]["signature"] == .string("sig_abc123"))
        #expect(replayedContent[1]["type"] == .string("redacted_thinking"))
        #expect(replayedContent[2]["type"] == .string("tool_use"))
    }

    @Test("Request validation fails loudly without transport")
    func requestValidation() async throws {
        let transport = MockTransport()
        let model = makeModel(transport: transport)

        let emptyKeyError = await captureAIError {
            try await makeModel(transport: transport, apiKey: "   ").generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(emptyKeyError?.kind == .configuration)

        let emptyModelError = await captureAIError {
            try await makeModel(transport: transport, modelID: "").generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(emptyModelError?.kind == .configuration)

        let emptyMessagesError = await captureAIError {
            try await model.generate(ModelRequest(messages: []))
        }
        #expect(emptyMessagesError?.kind == .configuration)
        #expect(emptyMessagesError?.path == "/messages")

        let badTemperatureError = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("Hi")], temperature: 1.5))
        }
        #expect(badTemperatureError?.kind == .configuration)
        #expect(badTemperatureError?.path == "/temperature")

        let badTopPError = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("Hi")], topP: -0.1))
        }
        #expect(badTopPError?.kind == .configuration)
        #expect(badTopPError?.path == "/top_p")

        let badStopError = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("Hi")], stopSequences: [""]))
        }
        #expect(badStopError?.kind == .configuration)
        #expect(badStopError?.path == "/stop_sequences")

        let badMaxTokensError = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("Hi")], maxOutputTokens: 0))
        }
        #expect(badMaxTokensError?.kind == .configuration)

        let emptyTextError = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("")]))
        }
        #expect(emptyTextError?.kind == .configuration)
        #expect(emptyTextError?.path == "/messages/0/content/0")

        let duplicateToolsError = await captureAIError {
            try await model.generate(ModelRequest(
                messages: [.user("Hi")],
                tools: [
                    ToolDescriptor(name: "dup", description: "A", schema: .object([:])),
                    ToolDescriptor(name: "dup", description: "B", schema: .object([:])),
                ]
            ))
        }
        #expect(duplicateToolsError?.kind == .configuration)
        #expect(duplicateToolsError?.path == "/tools/1")

        let scalarToolError = await captureAIError {
            try await model.generate(ModelRequest(
                messages: [.user("Hi")],
                tools: [ToolDescriptor(name: "scalar", description: "Scalar.", schema: .string())]
            ))
        }
        #expect(scalarToolError?.kind == .configuration)
        #expect(scalarToolError?.path == "/tools/0")

        let misplacedToolCallError = await captureAIError {
            try await model.generate(ModelRequest(
                messages: [.user(parts: [.toolCall(ToolCall(callID: "c1", name: "t", arguments: .object([:])))])]
            ))
        }
        #expect(misplacedToolCallError?.kind == .configuration)
        #expect(misplacedToolCallError?.path == "/messages/0/content/0")

        let misplacedToolResultError = await captureAIError {
            try await model.generate(ModelRequest(
                messages: [.assistant(parts: [.toolResult(ToolResult(callID: "c1", toolName: "t", outcome: .success(.object([:]))) )])]
            ))
        }
        #expect(misplacedToolResultError?.kind == .configuration)

        let nonObjectArgumentsError = await captureAIError {
            try await model.generate(ModelRequest(
                messages: [.assistant(parts: [.toolCall(ToolCall(callID: "c1", name: "t", arguments: .string("nope")))])]
            ))
        }
        #expect(nonObjectArgumentsError?.kind == .configuration)
        #expect(nonObjectArgumentsError?.path == "/messages/0/content/0/arguments")

        #expect(transport.requests.isEmpty)
    }

    @Test("Capability checks fail before transport")
    func capabilityChecks() async throws {
        let transport = MockTransport()
        let limited = makeModel(
            transport: transport,
            capabilities: ModelCapabilities(streaming: false, tools: false, structuredOutput: false)
        )
        let toolsError = await captureAIError {
            try await limited.generate(ModelRequest(
                messages: [.user("Hi")],
                tools: [ToolDescriptor(name: "t", description: "Tool.", schema: .object([:]))]
            ))
        }
        #expect(toolsError?.kind == .unsupportedCapability)

        let structuredError = await captureAIError {
            try await limited.generate(ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "x", schema: .object([:]))
            ))
        }
        #expect(structuredError?.kind == .unsupportedCapability)

        let (events, streamError) = await collectEventsAndError(
            limited.stream(ModelRequest(messages: [.user("Hi")]))
        )
        #expect(events.isEmpty)
        #expect(streamError?.kind == .unsupportedCapability)
        #expect(transport.requests.isEmpty)

        let combinedError = await captureAIError {
            try await makeModel(transport: transport).generate(ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "x", schema: .object(["a": .required(.string())])),
                tools: [ToolDescriptor(name: "t", description: "Tool.", schema: .object([:]))]
            ))
        }
        #expect(combinedError?.kind == .unsupportedCapability)
        #expect(transport.requests.isEmpty)
    }

    @Test("Invalid base URLs and continuation envelopes fail loudly")
    func baseURLAndContinuationValidation() async throws {
        let insecureURL = try #require(URL(string: "http://proxy.example.com"))
        let insecureError = await captureAIError {
            try await makeModel(transport: MockTransport(), baseURL: insecureURL)
                .generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(insecureError?.kind == .configuration)

        let loopbackURL = try #require(URL(string: "http://127.0.0.1:8080/v1"))
        let loopbackTransport = try MockTransport.sendFixture("response_text.json")
        _ = try await makeModel(transport: loopbackTransport, baseURL: loopbackURL)
            .generate(ModelRequest(messages: [.user("Hi")]))
        #expect(loopbackTransport.requests.first?.url.absoluteString == "http://127.0.0.1:8080/v1/messages")

        let prefixedURL = try #require(URL(string: "https://proxy.example/anthropic/"))
        let prefixedTransport = try MockTransport.sendFixture("response_text.json")
        _ = try await makeModel(transport: prefixedTransport, baseURL: prefixedURL)
            .generate(ModelRequest(messages: [.user("Hi")]))
        #expect(prefixedTransport.requests.first?.url.absoluteString == "https://proxy.example/anthropic/v1/messages")

        let identity = ModelIdentity(providerID: "anthropic", modelID: "claude-sonnet-4-5")
        let foreign = ModelContinuation(
            providerID: "openai",
            modelID: "gpt-x",
            payload: .object(["assistantContent": .array([])])
        )
        let foreignError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(
                ModelRequest(messages: [.user("Hi")], continuation: foreign)
            )
        }
        #expect(foreignError?.kind == .configuration)

        let unsupportedVersion = ModelContinuation(
            formatVersion: 2,
            providerID: identity.providerID,
            modelID: identity.modelID,
            payload: .object(["assistantContent": .array([])])
        )
        let versionError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(
                ModelRequest(messages: [.user("Hi")], continuation: unsupportedVersion)
            )
        }
        #expect(versionError?.kind == .unsupportedCapability)

        let badPayload = ModelContinuation(
            providerID: identity.providerID,
            modelID: identity.modelID,
            payload: .string("not-an-object")
        )
        let payloadError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(
                ModelRequest(messages: [.user("Hi")], continuation: badPayload)
            )
        }
        #expect(payloadError?.kind == .malformedProtocol)
        #expect(payloadError?.path == "/continuation")

        let thinkingOnly = ModelContinuation(
            providerID: identity.providerID,
            modelID: identity.modelID,
            payload: .object([
                "assistantContent": .array([
                    .object([
                        "type": .string("thinking"),
                        "thinking": .string("reasoning"),
                        "signature": .string("sig"),
                    ]),
                ]),
            ])
        )
        let noAssistantError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(
                ModelRequest(messages: [.user("Hi")], continuation: thinkingOnly)
            )
        }
        #expect(noAssistantError?.kind == .configuration)

        let unsignedThinking = ModelContinuation(
            providerID: identity.providerID,
            modelID: identity.modelID,
            payload: .object([
                "assistantContent": .array([
                    .object([
                        "type": .string("thinking"),
                        "thinking": .string("reasoning"),
                        "signature": .string(""),
                    ]),
                ]),
            ])
        )
        let unsignedError = await captureAIError {
            try await makeModel(transport: MockTransport()).generate(ModelRequest(
                messages: [.user("Hi"), .assistant("Reply")],
                continuation: unsignedThinking
            ))
        }
        #expect(unsignedError?.kind == .malformedProtocol)
        #expect(unsignedError?.path == "/continuation/assistantContent/0")
    }

    @Test("Provider and model descriptions omit credentials")
    func descriptionsRedactAPIKey() {
        let provider = AnthropicProvider(apiKey: "sk-ant-super-secret-canary")
        let model = provider.model("claude-sonnet-4-5")
        #expect(String(describing: provider).contains("sk-ant-super-secret-canary") == false)
        #expect(String(reflecting: provider).contains("sk-ant-super-secret-canary") == false)
        #expect(String(describing: model).contains("sk-ant-super-secret-canary") == false)
        #expect(String(reflecting: model).contains("sk-ant-super-secret-canary") == false)
        #expect(String(describing: model) == "AnthropicLanguageModel(providerID: anthropic, modelID: claude-sonnet-4-5)")
        #expect(model.identity == ModelIdentity(providerID: "anthropic", modelID: "claude-sonnet-4-5"))
    }

    @Test("Strict schema lowering carries descriptions and date-time format")
    func strictLoweringCarriesDescriptionsAndDateFormat() throws {
        let schema: Schema = .object([
            "due": .required(.string(format: .dateTime).describe("When it is due.")),
            "note": .optional(.string().describe("Optional note.")),
        ]).describe("A task.")
        let lowered = try AnthropicSchemaLowering.strictSchema(
            from: schema,
            identity: ModelIdentity(providerID: "anthropic", modelID: "claude-sonnet-4-5")
        )
        #expect(lowered["description"] == .string("A task."))
        let due = try #require(lowered["properties"]?["due"]?.objectValue)
        #expect(due["type"] == .string("string"))
        #expect(due["format"] == .string("date-time"))
        #expect(due["description"] == .string("When it is due."))
        let note = try #require(lowered["properties"]?["note"]?.objectValue)
        #expect(note["type"] == .string("string"))
        #expect(note["description"] == .string("Optional note."))
        #expect(lowered["required"] == .array([.string("due")]))
    }
}
