import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitAnthropic

private final class ToolCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func increment() { lock.lock(); value += 1; lock.unlock() }
}

private struct CountInput: Codable, Sendable {
    let n: Int
}

@Suite("Anthropic numeric precision")
struct AnthropicNumberPrecisionTests {
    @Test func lossyToolInputNeverReachesToolClosure() async throws {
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
        let body = #"{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"count","input":{"n":1.0000000000000001}}],"stop_reason":"tool_use","usage":{"input_tokens":1,"output_tokens":1}}"#
        let transport = MockTransport(onSend: { _ in
            HTTPResponse(statusCode: 200, headers: HTTPHeaders(), body: Data(body.utf8))
        })
        let error = await captureAIError {
            _ = try await generateText(
                model: makeModel(transport: transport),
                prompt: "Count.",
                tools: [countTool],
                runtime: AIRuntime(retry: .none)
            )
        }
        #expect(error?.kind == .malformedProtocol)
        #expect(counter.count == 0)
    }
}
