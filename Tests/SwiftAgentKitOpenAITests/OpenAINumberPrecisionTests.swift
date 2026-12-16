import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

private final class ToolCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

private struct CountInput: Codable, Sendable {
    let n: Int
}

@Suite("OpenAI numeric precision")
struct OpenAINumberPrecisionTests {
    @Test func lossyToolArgumentNeverReachesToolClosure() async throws {
        let counter = ToolCallCounter()
        let countTool = tool(
            "count",
            description: "Count.",
            input: CountInput.self,
            schema: .object(["n": .required(.integer())])
        ) { input, _ in
            counter.increment()
            return input.n
        }
        let body = #"{"choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"count","arguments":"{\"n\":1.0000000000000001}"}}]},"finish_reason":"tool_calls"}]}"#
        let transport = RecordingTransport(stubs: [.status(200, body: body)])
        let error = await captureError {
            _ = try await generateText(
                model: makeProvider(transport: transport).chat("gpt-4o-mini"),
                prompt: "Count.",
                tools: [countTool],
                runtime: AIRuntime(retry: .none)
            )
        }
        expectAIError(error, kind: .malformedProtocol, messageContains: "arguments were not valid JSON")
        #expect(counter.count == 0)
    }
}
