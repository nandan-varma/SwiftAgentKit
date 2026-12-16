import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI stream limits")
struct OpenAIStreamLimitTests {
    @Test func chatTextDeltasOverflowWithStreamCapacity() async throws {
        let sse = #"""
        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{"role":"assistant","content":"12345"},"finish_reason":null}]}

        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{"content":"67890"},"finish_reason":null}]}

        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

        """# + "\n"
        let transport = RecordingTransport(stubs: [.sse(sse)])
        let provider = OpenAIProvider(apiKey: "test-key", streamLimits: StreamLimits(maxStepBytes: 8), transport: transport)
        let error = await captureError {
            _ = try await collectModelEvents(provider.chat("gpt-4o-mini").stream(ModelRequest(messages: [.user("Hi")])))
        }
        let aiError = expectAIError(error, kind: .streamCapacity)
        #expect(aiError?.providerID == "openai")
        #expect(aiError?.modelID == "gpt-4o-mini")
    }

    @Test func chatToolArgumentDeltasOverflowWithStreamCapacity() async throws {
        let sse = #"""
        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"lookup","arguments":"{\"code\":"}}]},"finish_reason":null}]}

        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"SFO\"}"}}]},"finish_reason":null}]}

        data: {"id":"chatcmpl_1","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

        data: [DONE]

        """# + "\n"
        let transport = RecordingTransport(stubs: [.sse(sse)])
        let provider = OpenAIProvider(apiKey: "test-key", streamLimits: StreamLimits(maxStepBytes: 8), transport: transport)
        let error = await captureError {
            _ = try await collectModelEvents(provider.chat("gpt-4o-mini").stream(ModelRequest(messages: [.user("Hi")])))
        }
        expectAIError(error, kind: .streamCapacity)
    }

    @Test func responsesTextDeltasOverflowWithStreamCapacity() async throws {
        let sse = #"""
        data: {"type":"response.output_text.delta","output_index":0,"content_index":0,"item_id":"msg_1","delta":"123456789"}

        data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[]}}

        """# + "\n"
        let transport = RecordingTransport(stubs: [.sse(sse)])
        let provider = OpenAIProvider(apiKey: "test-key", streamLimits: StreamLimits(maxStepBytes: 8), transport: transport)
        let error = await captureError {
            _ = try await collectModelEvents(provider.responses("gpt-4.1").stream(ModelRequest(messages: [.user("Hi")])))
        }
        let aiError = expectAIError(error, kind: .streamCapacity)
        #expect(aiError?.providerID == "openai")
        #expect(aiError?.modelID == "gpt-4.1")
    }

    @Test func nonPositiveStreamLimitFailsConfigurationBeforeTransport() async throws {
        let transport = RecordingTransport(stubs: [])
        let provider = OpenAIProvider(apiKey: "test-key", streamLimits: StreamLimits(maxStepBytes: 0), transport: transport)
        let error = await captureError {
            _ = try await generateText(model: provider.chat("gpt-4o-mini"), prompt: "Hi")
        }
        expectAIError(error, kind: .configuration)
        #expect(transport.requestCount == 0)
    }
}
