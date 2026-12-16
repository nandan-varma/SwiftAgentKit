import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitAnthropic

@Suite("Anthropic stream limits")
struct AnthropicStreamLimitTests {
    private static let messageStart = #"""
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"claude-sonnet-4-5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":1,"output_tokens":1}}}

    """# + "\n"

    @Test func textDeltasOverflowWithStreamCapacity() async throws {
        let sse = Self.messageStart + #"""
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"12345"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"67890"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}

        event: message_stop
        data: {"type":"message_stop"}

        """# + "\n"
        let transport = MockTransport(onStream: { _ in
            makeStreamResponse(data: Data(sse.utf8), headers: HTTPHeaders(["request-id": "req_limit"]))
        })
        let model = makeModel(transport: transport, streamLimits: StreamLimits(maxStepBytes: 8))
        let result = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        let error = try #require(result.error)
        #expect(error.kind == .streamCapacity)
        #expect(error.providerID == "anthropic")
        #expect(error.modelID == "claude-sonnet-4-5")
        #expect(error.requestID == "req_limit")
        #expect(result.events.contains(.textDelta("12345")))
        #expect(!result.events.contains { if case .finish = $0 { return true } else { return false } })
    }

    @Test func toolArgumentDeltasOverflowWithStreamCapacity() async throws {
        let sse = Self.messageStart + #"""
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"lookup","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"code\":"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\"SFO\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":2}}

        event: message_stop
        data: {"type":"message_stop"}

        """# + "\n"
        let transport = MockTransport(onStream: { _ in
            makeStreamResponse(data: Data(sse.utf8))
        })
        let model = makeModel(transport: transport, streamLimits: StreamLimits(maxStepBytes: 8))
        let result = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        let error = try #require(result.error)
        #expect(error.kind == .streamCapacity)
    }

    @Test func thinkingDeltasOverflowWithStreamCapacity() async throws {
        let sse = Self.messageStart + #"""
        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"123456789"}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig"}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}

        event: message_stop
        data: {"type":"message_stop"}

        """# + "\n"
        let transport = MockTransport(onStream: { _ in
            makeStreamResponse(data: Data(sse.utf8))
        })
        let model = makeModel(transport: transport, streamLimits: StreamLimits(maxStepBytes: 8))
        let result = await collectEventsAndError(model.stream(ModelRequest(messages: [.user("Hi")])))
        let error = try #require(result.error)
        #expect(error.kind == .streamCapacity)
    }

    @Test func nonPositiveStreamLimitFailsConfigurationBeforeTransport() async throws {
        let transport = MockTransport()
        let model = makeModel(transport: transport, streamLimits: StreamLimits(maxStepBytes: 0))
        let error = await captureAIError {
            try await model.generate(ModelRequest(messages: [.user("Hi")]))
        }
        #expect(error?.kind == .configuration)
        #expect(transport.requests.isEmpty)
    }
}
