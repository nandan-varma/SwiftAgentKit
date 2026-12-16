import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

private final class IncompleteOpenAIToolCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

private struct IncompleteOpenAIToolInput: Codable, Sendable {
    let code: String
}

@Suite("OpenAI incomplete tool steps")
struct OpenAIIncompleteToolTests {
    private func makeTool(_ counter: IncompleteOpenAIToolCounter) -> Tool {
        tool(
            "lookup_airport",
            description: "Lookup.",
            input: IncompleteOpenAIToolInput.self,
            schema: .object(["code": .required(.string())])
        ) { input, _ in
            counter.increment()
            return input.code
        }
    }

    @Test func chatBufferedIncompleteToolCallDoesNotDispatch() async throws {
        let counter = IncompleteOpenAIToolCounter()
        let body = #"{"choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"lookup_airport","arguments":"{\"code\":\"SFO\"}"}}]},"finish_reason":"length"}]}"#
        let transport = RecordingTransport(stubs: [.status(200, body: body)])
        let error = await captureError {
            _ = try await generateText(
                model: makeProvider(transport: transport).chat("gpt-4o-mini"),
                prompt: "Hi",
                tools: [makeTool(counter)],
                runtime: AIRuntime(retry: .none)
            )
        }
        expectAIError(error, kind: .malformedProtocol)
        #expect(counter.count == 0)
    }

    @Test func chatStreamedIncompleteToolCallDoesNotDispatch() async throws {
        let counter = IncompleteOpenAIToolCounter()
        let sse = """
        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup_airport","arguments":"{\"code\":\"SFO\"}"}}]},"finish_reason":null}]}

        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{},"finish_reason":"length"}]}

        data: [DONE]

        """
        let transport = RecordingTransport(stubs: [.sse(sse)])
        let error = await captureError {
            _ = try await collectRunEvents(streamText(
                model: makeProvider(transport: transport).chat("gpt-4o-mini"),
                prompt: "Hi",
                tools: [makeTool(counter)],
                runtime: AIRuntime(retry: .none)
            ))
        }
        expectAIError(error, kind: .malformedProtocol)
        #expect(counter.count == 0)
    }

    @Test func responsesIncompleteToolCallDoesNotDispatch() async throws {
        let counter = IncompleteOpenAIToolCounter()
        let body = #"{"id":"resp_1","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[{"type":"function_call","call_id":"call_1","name":"lookup_airport","arguments":"{\"code\":\"SFO\"}"}],"usage":{"input_tokens":1,"output_tokens":1,"total_tokens":2}}"#
        let transport = RecordingTransport(stubs: [.status(200, body: body)])
        let error = await captureError {
            _ = try await generateText(
                model: makeProvider(transport: transport).responses("gpt-4.1"),
                prompt: "Hi",
                tools: [makeTool(counter)],
                runtime: AIRuntime(retry: .none)
            )
        }
        expectAIError(error, kind: .malformedProtocol)
        #expect(counter.count == 0)
    }
}
