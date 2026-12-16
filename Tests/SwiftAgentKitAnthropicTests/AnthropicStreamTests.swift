import Foundation
import Testing
import SwiftAgentKit
@testable import SwiftAgentKitAnthropic

@Suite("Anthropic streaming")
struct AnthropicStreamTests {
    @Test("Text stream emits incremental deltas then a single terminal step")
    func textStream() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse"))
        let model = makeModel(transport: transport)
        let events = try await collectEvents(model.stream(ModelRequest(messages: [.user("Hello, Claude")])))

        #expect(events.count == 4)
        #expect(events[0] == .textDelta("Héllo"))
        #expect(events[1] == .textDelta(" 🌤"))
        #expect(events[2] == .textDelta(" world"))
        guard case .finish(let step) = events[3] else {
            Issue.record("Expected the last event to be a finish event.")
            return
        }
        #expect(step.parts == [.text("Héllo 🌤 world")])
        #expect(step.text == "Héllo 🌤 world")
        #expect(step.finishReason == .stop)
        #expect(step.usage == TokenUsage(
            inputTokens: 18,
            outputTokens: 10,
            totalTokens: nil,
            cachedInputTokens: 4,
            reasoningTokens: nil
        ))
        #expect(step.continuation == nil)
    }

    @Test("CRLF line endings split across chunks decode identically")
    func crlfStreaming() async throws {
        let lf = try Fixture.string("stream_text.sse")
        let crlf = Data(lf.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        let transport = MockTransport.stream(makeStreamResponse(data: crlf, chunkSize: 4))
        let model = makeModel(transport: transport)
        let events = try await collectEvents(model.stream(ModelRequest(messages: [.user("Hello, Claude")])))
        guard case .finish(let step)? = events.last else {
            Issue.record("Expected a finish event.")
            return
        }
        #expect(step.text == "Héllo 🌤 world")
        #expect(step.finishReason == .stop)
        #expect(step.usage == TokenUsage(
            inputTokens: 18,
            outputTokens: 10,
            totalTokens: nil,
            cachedInputTokens: 4,
            reasoningTokens: nil
        ))
    }

    @Test("Byte-by-byte chunking produces identical normalized events")
    func byteBoundaryStreaming() async throws {
        let whole = try await collectEvents(
            makeModel(transport: MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse")))
                .stream(ModelRequest(messages: [.user("Hello, Claude")]))
        )
        let chunked = try await collectEvents(
            makeModel(transport: MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse", chunkSize: 1)))
                .stream(ModelRequest(messages: [.user("Hello, Claude")]))
        )
        #expect(chunked == whole)
    }

    @Test("Provider yields a text delta before the stream receives terminal bytes")
    func incrementalDelivery() async throws {
        let fixture = try Fixture.string("stream_text.sse")
        let frames = fixture.components(separatedBy: "\n\n").filter { !$0.isEmpty }
        #expect(frames.count == 10)
        let firstChunk = frames[0...3].joined(separator: "\n\n") + "\n\n"
        let remainingChunk = frames[4...].joined(separator: "\n\n") + "\n\n"

        let (rawStream, rawContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let transport = MockTransport(onStream: { _ in
            HTTPStreamResponse(statusCode: 200, headers: HTTPHeaders(), body: HTTPByteStream(rawStream))
        })
        let model = makeModel(transport: transport)
        let stream = model.stream(ModelRequest(messages: [.user("Hello, Claude")]))
        var iterator = stream.makeAsyncIterator()

        rawContinuation.yield(Data(firstChunk.utf8))
        let first = try await iterator.next()
        #expect(first == .textDelta("Héllo"))

        rawContinuation.yield(Data(remainingChunk.utf8))
        rawContinuation.finish()
        var remaining: [ModelStreamEvent] = []
        while let event = try await iterator.next() {
            remaining.append(event)
        }
        #expect(remaining.count == 3)
        #expect(remaining[0] == .textDelta(" 🌤"))
        #expect(remaining[1] == .textDelta(" world"))
        guard case .finish(let step) = remaining[2] else {
            Issue.record("Expected a finish event.")
            return
        }
        #expect(step.text == "Héllo 🌤 world")
    }

    @Test("Tool stream emits input start and argument fragments then complete tool calls")
    func toolStream() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_tool_use.sse", chunkSize: 5))
        let model = makeModel(transport: transport)
        let events = try await collectEvents(model.stream(ModelRequest(
            messages: [.user("Which city is SFO?")],
            tools: [ToolDescriptor(
                name: "lookup_airport",
                description: "Look up the city for SFO or JFK.",
                schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
            )]
        )))

        let expectedStep = ModelStep(
            parts: [
                .text("Let me look that up."),
                .toolCall(ToolCall(
                    callID: "toolu_stream_1",
                    name: "lookup_airport",
                    arguments: .object(["code": .string("SFO")])
                )),
            ],
            finishReason: .toolCalls,
            usage: TokenUsage(inputTokens: 50, outputTokens: 23),
            continuation: nil
        )
        let expected: [ModelStreamEvent] = [
            .textDelta("Let me look that up."),
            .toolInputStarted(ToolInputStarted(callID: "toolu_stream_1", name: "lookup_airport")),
            .toolInputDelta(ToolInputDelta(callID: "toolu_stream_1", delta: "{\"co")),
            .toolInputDelta(ToolInputDelta(callID: "toolu_stream_1", delta: "de\": \"SFO\"}")),
            .finish(expectedStep),
        ]
        #expect(events == expected)
    }

    @Test("Thinking blocks stream into continuation replay while text streams normally")
    func thinkingStream() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_thinking.sse", chunkSize: 7))
        let model = makeModel(transport: transport)
        let events = try await collectEvents(model.stream(ModelRequest(messages: [.user("Hi")])))

        #expect(events.count == 2)
        #expect(events[0] == .textDelta("Done."))
        guard case .finish(let step) = events[1] else {
            Issue.record("Expected a finish event.")
            return
        }
        #expect(step.parts == [.text("Done.")])
        #expect(step.finishReason == .stop)
        #expect(step.usage == TokenUsage(
            inputTokens: 40,
            outputTokens: 9,
            totalTokens: nil,
            cachedInputTokens: nil,
            reasoningTokens: 4
        ))
        let continuation = try #require(step.continuation)
        let expectedPayload: JSONValue = .object([
            "assistantContent": .array([
                .object([
                    "type": .string("thinking"),
                    "thinking": .string("First reason."),
                    "signature": .string("sig_stream_xyz789"),
                ]),
                .object([
                    "type": .string("redacted_thinking"),
                    "data": .string("blob_stream"),
                ]),
            ]),
        ])
        #expect(continuation.payload == expectedPayload)
        #expect(continuation.matches(ModelIdentity(providerID: "anthropic", modelID: "claude-sonnet-4-5")))
    }

    @Test("Cumulative message_delta usage overrides only fields it reports")
    func usageMergeStream() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_usage_details.sse"))
        let model = makeModel(transport: transport)
        let events = try await collectEvents(model.stream(ModelRequest(messages: [.user("Hi")])))
        guard case .finish(let step)? = events.last else {
            Issue.record("Expected a finish event.")
            return
        }
        #expect(step.finishReason == .length)
        #expect(step.usage == TokenUsage(
            inputTokens: 17,
            outputTokens: 32,
            totalTokens: nil,
            cachedInputTokens: 3,
            reasoningTokens: 5
        ))
    }

    @Test("In-stream error events map to typed provider errors without exposing raw payloads")
    func inStreamErrors() async throws {
        let headers = HTTPHeaders(["request-id": "req_stream_error"])
        let transport = MockTransport.stream(try makeStreamResponse(
            fixture: "stream_error.sse",
            headers: headers
        ))
        let model = makeModel(transport: transport)
        let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        #expect(events.isEmpty)
        let overloaded = try #require(error)
        #expect(overloaded.kind == .providerStatus(529))
        #expect(overloaded.isRetryable)
        #expect(overloaded.providerID == "anthropic")
        #expect(overloaded.modelID == "claude-sonnet-4-5")
        #expect(overloaded.requestID == "req_stream_error")
        #expect(overloaded.message.contains("CANARY_STREAM_TEXT") == false)
        #expect(overloaded.description.contains("CANARY_STREAM_TEXT") == false)

        let invalidTransport = MockTransport.stream(try makeStreamResponse(
            fixture: "stream_error_invalid_request.sse",
            headers: headers
        ))
        let (invalidEvents, invalidError) = await collectEventsAndError(
            makeModel(transport: invalidTransport).stream(ModelRequest(messages: [.user("Hi")]))
        )
        #expect(invalidEvents.isEmpty)
        let invalid = try #require(invalidError)
        #expect(invalid.kind == .providerRejected)
        #expect(invalid.isRetryable == false)
        #expect(invalid.message.contains("invalid_request_error"))
        #expect(invalid.message.contains("CANARY_STREAM_TEXT") == false)
        #expect(invalid.requestID == "req_stream_error")
    }

    @Test("Truncated streams fail after emitting already received deltas")
    func truncatedStream() async throws {
        let headers = HTTPHeaders(["request-id": "req_truncated"])
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_truncated.sse", headers: headers))
        let model = makeModel(transport: transport)
        let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        #expect(events == [.textDelta("Partial")])
        let aiError = try #require(error)
        #expect(aiError.kind == .malformedProtocol)
        #expect(aiError.message.contains("message_stop"))
        #expect(aiError.providerID == "anthropic")
        #expect(aiError.requestID == "req_truncated")
    }

    @Test("Malformed tool argument JSON fails at block stop without a finish event")
    func malformedToolArguments() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_bad_tool_json.sse"))
        let model = makeModel(transport: transport)
        let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        #expect(events == [
            .toolInputStarted(ToolInputStarted(callID: "toolu_bad", name: "lookup_airport")),
            .toolInputDelta(ToolInputDelta(callID: "toolu_bad", delta: "{\"code\": " )),
        ])
        let aiError = try #require(error)
        #expect(aiError.kind == .malformedProtocol)
        #expect(aiError.message.contains("tool call arguments"))
    }

    @Test("Malformed stream frames fail with protocol errors and no finish event")
    func malformedStreamFrames() async throws {
        let cases: [(fixture: String, messageFragment: String)] = [
            ("stream_malformed_data.sse", "valid JSON"),
            ("stream_unknown_event.sse", "unsupported event type"),
            ("stream_block_before_start.sse", "before message_start"),
        ]
        for testCase in cases {
            let transport = MockTransport.stream(try makeStreamResponse(fixture: testCase.fixture))
            let model = makeModel(transport: transport)
            let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
            #expect(events.isEmpty)
            let aiError = try #require(error)
            #expect(aiError.kind == .malformedProtocol)
            #expect(aiError.message.contains(testCase.messageFragment))
            #expect(aiError.providerID == "anthropic")
        }
    }

    @Test("SSE size limits surface as stream capacity errors with provider context")
    func sseCapacityError() async throws {
        let transport = MockTransport.stream(try makeStreamResponse(fixture: "stream_text.sse"))
        let model = makeModel(transport: transport, sseLimits: SSEParsingLimits(maxEventBytes: 32))
        let (events, error) = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        #expect(events.isEmpty)
        let aiError = try #require(error)
        #expect(aiError.kind == .streamCapacity)
        #expect(aiError.providerID == "anthropic")
        #expect(aiError.modelID == "claude-sonnet-4-5")
    }
}
