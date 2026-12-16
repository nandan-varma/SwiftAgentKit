import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitAnthropic

private final class IncompleteToolCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

private struct IncompleteToolInput: Codable, Sendable {
    let code: String
}

@Suite("Anthropic incomplete tool steps")
struct AnthropicIncompleteToolTests {
    private func makeTool(_ counter: IncompleteToolCounter) -> Tool {
        tool(
            "lookup_airport",
            description: "Lookup.",
            input: IncompleteToolInput.self,
            schema: .object(["code": .required(.string())])
        ) { input, _ in
            counter.increment()
            return input.code
        }
    }

    @Test func bufferedIncompleteToolUseDoesNotDispatch() async throws {
        let counter = IncompleteToolCounter()
        let body = #"{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"lookup_airport","input":{"code":"SFO"}}],"stop_reason":"max_tokens","usage":{"input_tokens":10,"output_tokens":5}}"#
        let transport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: Data(body.utf8))
        })
        let error = await captureAIError {
            _ = try await generateText(
                model: makeModel(transport: transport),
                prompt: "Hi",
                tools: [makeTool(counter)],
                runtime: AIRuntime(retry: .none)
            )
        }
        #expect(error?.kind == .malformedProtocol)
        #expect(counter.count == 0)
    }

    @Test func streamedIncompleteToolUseWithoutArgumentsDoesNotDispatch() async throws {
        let counter = IncompleteToolCounter()
        let sse = """
        event: message_start
        data: {"type":"message_start","message":{"id":"msg_stream_1","type":"message","role":"assistant","model":"claude-sonnet-4-5","content":[],"stop_reason":null,"stop_sequence":null,"usage":{"input_tokens":10,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"lookup_airport","input":{}}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"max_tokens","stop_sequence":null},"usage":{"output_tokens":5}}

        event: message_stop
        data: {"type":"message_stop"}

        """
        let transport = MockTransport(onStream: { _ in
            makeStreamResponse(data: Data(sse.utf8))
        })
        let error = await captureAIError {
            for try await _ in streamText(
                model: makeModel(transport: transport),
                prompt: "Hi",
                tools: [makeTool(counter)],
                runtime: AIRuntime(retry: .none)
            ) {}
        }
        #expect(error?.kind == .malformedProtocol)
        #expect(counter.count == 0)
    }
}
