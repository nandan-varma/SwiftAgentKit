import Foundation
import Testing
@testable import SwiftAgentKit

final class ToolSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedInputs: [AirportInput] = []
    private var storedContexts: [ToolContext] = []

    var inputs: [AirportInput] {
        lock.lock()
        defer { lock.unlock() }
        return storedInputs
    }

    var contexts: [ToolContext] {
        lock.lock()
        defer { lock.unlock() }
        return storedContexts
    }

    func record(_ input: AirportInput, _ context: ToolContext) {
        lock.lock()
        storedInputs.append(input)
        storedContexts.append(context)
        lock.unlock()
    }
}

func makeSpyTool(_ spy: ToolSpy, name: String = "lookup_airport") -> Tool {
    tool(
        name,
        description: "Look up the city for SFO or JFK.",
        input: AirportInput.self,
        schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
    ) { input, context in
        spy.record(input, context)
        return Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
    }
}

func toolCallStep(callID: String, name: String = "lookup_airport", code: String = "SFO", text: String = "", usage: TokenUsage = TokenUsage()) -> ModelStep {
    ModelStep(
        parts: [
            .text(text),
            .toolCall(ToolCall(callID: callID, name: name, arguments: .object(["code": .string(code)]))),
        ],
        finishReason: .toolCalls,
        usage: usage
    )
}

struct StrictPickInput: Decodable, Sendable {
    let code: String

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let code = try container.decode(String.self, forKey: .code)
        guard code == "SFO" else {
            throw DecodingError.dataCorrupted(.init(codingPath: container.codingPath, debugDescription: "Only SFO decodes."))
        }
        self.code = code
    }

    enum CodingKeys: String, CodingKey {
        case code
    }
}


private final class RecordingNativeToolModel: NativeToolCallingModel, @unchecked Sendable {
    let identity: ModelIdentity
    let capabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: false)
    private let lock = NSLock()
    private var recordedRequests: [ModelRequest] = []
    private var recordedToolNames: [[String]] = []
    private let step: ModelStep
    private let delta: String

    init(step: ModelStep, providerID: String = "native", delta: String = "") {
        self.identity = ModelIdentity(providerID: providerID, modelID: "test")
        self.step = step
        self.delta = delta
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    var toolNames: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return recordedToolNames
    }

    private func record(_ request: ModelRequest, tools: [Tool]) {
        lock.lock()
        recordedRequests.append(request)
        recordedToolNames.append(tools.map(\.name))
        lock.unlock()
    }

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        step
    }

    func generate(_ request: ModelRequest, tools: [Tool]) async throws -> ModelStep {
        record(request, tools: tools)
        return step
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        let step = self.step
        let delta = self.delta
        return ModelStepStream { continuation in
            if !delta.isEmpty {
                _ = continuation.yield(.textDelta(delta))
            }
            _ = continuation.yield(.finish(step))
            continuation.finish()
        }
    }

    func stream(_ request: ModelRequest, tools: [Tool]) -> ModelStepStream {
        record(request, tools: tools)
        return stream(ModelRequest())
    }
}

@Suite("ToolLoopAgent")
struct ToolLoopTests {
    @Test func runsToolRoundTripAndBuildsProviderLegalConversation() async throws {
        let spy = ToolSpy()
        let airport = makeSpyTool(spy)
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .text("Looking up SFO."),
                    .toolCall(ToolCall(callID: "call_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
                ],
                finishReason: .toolCalls,
                usage: TokenUsage(inputTokens: 10, outputTokens: 5)
            )),
            .step(ModelStep(
                text: "SFO serves San Francisco.",
                finishReason: .stop,
                usage: TokenUsage(inputTokens: 20, outputTokens: 7)
            )),
        ])
        let agent = try ToolLoopAgent(
            model: model,
            tools: [airport],
            stopWhen: .stepCount(4)
        )
        let reply = try await agent.generate(prompt: "Which city does SFO serve?")
        #expect(reply.text == "SFO serves San Francisco.")
        #expect(reply.output == "SFO serves San Francisco.")
        #expect(reply.finishReason == .stop)
        #expect(reply.usage.inputTokens == 30)
        #expect(reply.usage.outputTokens == 12)
        #expect(reply.usage.totalTokens == nil)
        #expect(reply.steps.count == 2)
        #expect(reply.steps[0].number == 1)
        #expect(reply.steps[0].text == "Looking up SFO.")
        #expect(reply.steps[0].toolCalls.map(\.callID) == ["call_1"])
        #expect(reply.steps[0].toolResults.count == 1)
        let toolResult = try #require(reply.steps[0].toolResults.first)
        #expect(toolResult.callID == "call_1")
        #expect(toolResult.toolName == "lookup_airport")
        #expect(!toolResult.isError)
        #expect(toolResult.outcome == .success(.object(["city": .string("San Francisco")])))
        #expect(reply.steps[1].text == "SFO serves San Francisco.")
        #expect(reply.pendingToolCalls.isEmpty)

        #expect(spy.inputs == [AirportInput(code: "SFO")])
        let context = try #require(spy.contexts.first)
        #expect(context.runID == reply.runID)
        #expect(context.step == 1)
        #expect(context.callID == "call_1")

        #expect(reply.conversation.messages.count == 4)
        #expect(reply.conversation.messages[0] == .user("Which city does SFO serve?"))
        if case .toolCall(let call) = reply.conversation.messages[1].parts[1] {
            #expect(call.callID == "call_1")
        } else {
            Issue.record("Expected assistant tool-call part in portable history.")
        }
        #expect(reply.conversation.messages[2].role == .user)
        if case .toolResult(let result) = reply.conversation.messages[2].parts[0] {
            #expect(result.outcome == toolResult.outcome)
        } else {
            Issue.record("Expected tool result message part.")
        }
        #expect(reply.conversation.messages[3] == .assistant("SFO serves San Francisco."))

        #expect(model.recordedRequests.count == 2)
        let secondRequest = model.recordedRequests[1]
        #expect(secondRequest.messages.count == 3)
        #expect(secondRequest.tools.map(\.name) == ["lookup_airport"])
        #expect(secondRequest.tools[0].schema == airport.schema)
        #expect(secondRequest.tools[0].jsonSchema["type"] == .string("object"))
    }

    @Test func designToolAndAgentCallSitesCompile() async throws {
        let airport = tool(
            "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
        ) { input, _ in
            Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
        }
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "JFK")),
            .step(ModelStep(text: "New York")),
        ])
        let agent = try ToolLoopAgent(
            model: model,
            tools: [airport],
            stopWhen: .stepCount(4)
        )
        let reply = try await agent.generate(prompt: "Which city does SFO serve?")
        #expect(reply.text == "New York")

        let streamModel = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "SFO")),
            .step(ModelStep(text: "San Francisco")),
        ])
        let streamingAgent = try ToolLoopAgent(model: streamModel, tools: [airport], stopWhen: .stepCount(4))
        let run = streamingAgent.stream(prompt: "Which city does SFO serve?")
        defer { run.cancel() }
        var final: GenerationResult<String>?
        for try await event in run {
            switch event {
            case .stepStarted(let number):
                #expect(number >= 1)
            case .toolCall(let call):
                #expect(call.name == "lookup_airport")
            case .toolResult(let result):
                #expect(result.callID == "c1")
            case .textDelta:
                break
            case .finish(let result):
                final = result
            default:
                break
            }
        }
        #expect(final?.text == "San Francisco")
        #expect(final?.finishReason == .stop)
    }

    @Test func invalidInputNeverReachesToolClosure() async throws {
        let spy = ToolSpy()
        let airport = makeSpyTool(spy)
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "bad_1", code: "LAX")),
            .step(ModelStep(text: "Sorry, I can only look up SFO and JFK.")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [airport])
        let reply = try await agent.generate(prompt: "LAX?")
        #expect(spy.inputs.isEmpty)
        let result = try #require(reply.steps[0].toolResults.first)
        #expect(result.isError)
        let failure = try #require(result.failure)
        #expect(failure.code == .invalidInput)
        #expect(failure.issues.count == 1)
        #expect(failure.issues.first?.pointer == "/code")
        #expect(failure.issues.first?.code == .notAllowed)
        #expect(failure.message.contains("/code"))
        #expect(!failure.message.contains("LAX"))
        let modelContent = try result.modelContent()
        #expect(modelContent == failure.message)
        #expect(reply.finishReason == .stop)

        // Missing and extra fields are also rejected as typed outcomes before the closure.
        let schemaErrorModel = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [.toolCall(ToolCall(callID: "bad_2", name: "lookup_airport", arguments: .object(["code": .string("SFO"), "extra": .bool(true)])))],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "done")),
        ])
        let agent2 = try ToolLoopAgent(model: schemaErrorModel, tools: [airport])
        let reply2 = try await agent2.generate(prompt: "x")
        #expect(spy.inputs.isEmpty)
        let failure2 = try #require(reply2.steps[0].toolResults.first?.failure)
        #expect(failure2.code == .invalidInput)
        #expect(failure2.issues.first?.pointer == "/extra")
        #expect(failure2.issues.first?.code == .additionalProperty)
    }

    @Test func decodingFailureNeverReachesClosure() async throws {
        let spy = ToolSpy()
        let strictTool = tool(
            "lookup_airport",
            description: "Strict decode.",
            input: StrictPickInput.self,
            schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
        ) { input, context in
            spy.record(AirportInput(code: input.code), context)
            return Airport(city: "x")
        }
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "JFK")),
            .step(ModelStep(text: "done")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [strictTool])
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.isEmpty)
        let failure = try #require(reply.steps[0].toolResults.first?.failure)
        #expect(failure.code == .decodingFailed)
        #expect(!failure.message.contains("Only SFO decodes"))
    }

    @Test func closureErrorIsRedactedIntoExecutionFailure() async throws {
        struct Boom: LocalizedError {
            var errorDescription: String? { "top secret database password" }
        }
        let failingTool = tool(
            "explode",
            description: "Fails.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ -> Airport in
            throw Boom()
        }
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [.toolCall(ToolCall(callID: "c1", name: "explode", arguments: .object(["code": .string("SFO")])))],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "recovered")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [failingTool])
        let reply = try await agent.generate(prompt: "x")
        let result = try #require(reply.steps[0].toolResults.first)
        #expect(result.isError)
        let failure = try #require(result.failure)
        #expect(failure.code == .executionFailed)
        #expect(!failure.message.contains("top secret"))
        #expect(failure.message == "Tool 'explode' failed during execution.")
        #expect(try result.modelContent() == failure.message)
        #expect(reply.text == "recovered")
    }

    @Test func encodingFailureAndOversizedResultBecomeTypedFailures() async throws {
        let nanTool = tool(
            "nan_tool",
            description: "Returns a non-finite number.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ in Double.nan }
        let hugeTool = tool(
            "huge_tool",
            description: "Returns too much data.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ in String(repeating: "a", count: JSONParsingLimits.default.maxBytes + 1) }

        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(callID: "c1", name: "nan_tool", arguments: .object(["code": .string("SFO")]))),
                    .toolCall(ToolCall(callID: "c2", name: "huge_tool", arguments: .object(["code": .string("SFO")]))),
                ],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "done")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [nanTool, hugeTool])
        let reply = try await agent.generate(prompt: "x")
        let results = reply.steps[0].toolResults
        #expect(results.count == 2)
        #expect(results[0].failure?.code == .encodingFailed)
        #expect(results[1].failure?.code == .resultTooLarge)
    }

    @Test func unknownToolBecomesTypedFailureOutcome() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "u1", name: "missing_tool")),
            .step(ModelStep(text: "done")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.isEmpty)
        let result = try #require(reply.steps[0].toolResults.first)
        #expect(result.isError)
        #expect(result.failure?.code == .unknownTool)
        #expect(result.callID == "u1")
        #expect(result.toolName == "missing_tool")
    }

    @Test func executesMultipleCallsSequentiallyInModelOrder() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(callID: "c1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
                    .toolCall(ToolCall(callID: "c2", name: "lookup_airport", arguments: .object(["code": .string("LAX")]))),
                    .toolCall(ToolCall(callID: "c3", name: "lookup_airport", arguments: .object(["code": .string("JFK")]))),
                    .toolCall(ToolCall(callID: "c4", name: "unknown", arguments: .object([:]))),
                ],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "all done")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.map(\.code) == ["SFO", "JFK"])
        let results = reply.steps[0].toolResults
        #expect(results.map(\.callID) == ["c1", "c2", "c3", "c4"])
        #expect(results[0].outcome == .success(.object(["city": .string("San Francisco")])))
        #expect(results[1].failure?.code == .invalidInput)
        #expect(results[2].outcome == .success(.object(["city": .string("New York")])))
        #expect(results[3].failure?.code == .unknownTool)
        let secondRequest = model.recordedRequests[1]
        #expect(secondRequest.messages.count == 3)
        let toolResultParts = secondRequest.messages[2].parts
        #expect(toolResultParts.count == 4)
        if case .toolResult(let result) = toolResultParts[3] {
            #expect(result.callID == "c4")
        } else {
            Issue.record("Expected fourth tool result.")
        }
    }

    @Test func rejectsDuplicateCallIDsAndMalformedFramingBeforeDispatch() async {
        // Duplicate call ID in one step.
        let spy = ToolSpy()
        let duplicateModel = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(callID: "same", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
                    .toolCall(ToolCall(callID: "same", name: "lookup_airport", arguments: .object(["code": .string("JFK")]))),
                ],
                finishReason: .toolCalls
            )),
        ])
        let duplicateAgent = try? ToolLoopAgent(model: duplicateModel, tools: [makeSpyTool(spy)])
        let duplicateError = await expectThrown { try await duplicateAgent?.generate(prompt: "x") }
        expectAIError(duplicateError, kind: .malformedProtocol)
        #expect(spy.inputs.isEmpty)

        // Repeated call ID across steps.
        let repeatSpy = ToolSpy()
        let repeatModel = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "reused")),
            .step(toolCallStep(callID: "reused")),
        ])
        let repeatAgent = try? ToolLoopAgent(model: repeatModel, tools: [makeSpyTool(repeatSpy)])
        let repeatError = await expectThrown { try await repeatAgent?.generate(prompt: "x") }
        expectAIError(repeatError, kind: .malformedProtocol)
        #expect(repeatSpy.inputs.count == 1)

        // Empty ID and empty name.
        let emptyIDModel = MockLanguageModel(replies: [
            .step(ModelStep(parts: [.toolCall(ToolCall(callID: "", name: "lookup_airport", arguments: .object([:]))), ], finishReason: .toolCalls)),
        ])
        let emptyIDError = await expectThrown { try await ToolLoopAgent(model: emptyIDModel, tools: [makeSpyTool(ToolSpy())]).generate(prompt: "x") }
        expectAIError(emptyIDError, kind: .malformedProtocol)

        let emptyNameModel = MockLanguageModel(replies: [
            .step(ModelStep(parts: [.toolCall(ToolCall(callID: "c1", name: "", arguments: .object([:]))), ], finishReason: .toolCalls)),
        ])
        let emptyNameError = await expectThrown { try await ToolLoopAgent(model: emptyNameModel, tools: [makeSpyTool(ToolSpy())]).generate(prompt: "x") }
        expectAIError(emptyNameError, kind: .malformedProtocol)

        // toolCalls finish reason with no proposals.
        let emptyFinishModel = MockLanguageModel(replies: [.step(ModelStep(text: "hi", finishReason: .toolCalls))])
        let emptyFinishError = await expectThrown { try await ToolLoopAgent(model: emptyFinishModel).generate(prompt: "x") }
        expectAIError(emptyFinishError, kind: .malformedProtocol)
    }

    @Test func stepCountStopConditionStopsBeforeDispatchOnFinalStep() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", text: "first", usage: TokenUsage(inputTokens: 1, outputTokens: 1))),
            .step(toolCallStep(callID: "c2", text: "second", usage: TokenUsage(inputTokens: 2, outputTokens: 2))),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)], stopWhen: .stepCount(2))
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.count == 1)
        #expect(reply.finishReason == .stepLimit)
        #expect(reply.pendingToolCalls.map(\.callID) == ["c2"])
        #expect(reply.steps.count == 2)
        #expect(reply.steps[1].toolCalls.map(\.callID) == ["c2"])
        #expect(reply.steps[1].toolResults.isEmpty)
        #expect(reply.text == "second")
        #expect(reply.usage == TokenUsage(inputTokens: 3, outputTokens: 3))
        #expect(model.callCount == 2)
        #expect(reply.conversation.messages.count == 3)
        #expect(reply.conversation.messages.last?.role == .user)
    }

    @Test func defaultStepBudgetLimitsRunToEightSteps() async throws {
        let spy = ToolSpy()
        let replies = (1...8).map { index in
            MockLanguageModel.Reply.step(toolCallStep(callID: "c\(index)", usage: TokenUsage(inputTokens: 1, outputTokens: 1)))
        }
        let model = MockLanguageModel(replies: replies)
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.count == 7)
        #expect(reply.finishReason == .stepLimit)
        #expect(reply.pendingToolCalls.count == 1)
        #expect(reply.pendingToolCalls.first?.callID == "c8")
        #expect(reply.steps.count == 8)
        #expect(reply.usage.inputTokens == 8)
        #expect(model.callCount == 8)
    }

    @Test func toolProposalBudgetStopsAtSixteen() async throws {
        let spy = ToolSpy()
        func eightCalls(prefix: String) -> ModelStep {
            ModelStep(
                parts: (1...8).map { index in
                    .toolCall(ToolCall(callID: "\(prefix)\(index)", name: "lookup_airport", arguments: .object(["code": .string("SFO")])))
                },
                finishReason: .toolCalls
            )
        }
        let sixteenModel = MockLanguageModel(replies: [
            .step(eightCalls(prefix: "a")),
            .step(eightCalls(prefix: "b")),
        ])
        let agent = try ToolLoopAgent(model: sixteenModel, tools: [makeSpyTool(spy)])
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.count == 16)
        #expect(reply.finishReason == .toolLimit)
        #expect(reply.pendingToolCalls.isEmpty)
        #expect(reply.steps.count == 2)
        #expect(reply.steps[1].toolResults.count == 8)
        #expect(reply.conversation.messages.count == 5)
        #expect(sixteenModel.callCount == 2)

        let overBudgetTool = ToolSpy()
        let seventeenCalls = ModelStep(
            parts: (1...17).map { index in
                .toolCall(ToolCall(callID: "x\(index)", name: "lookup_airport", arguments: .object(["code": .string("SFO")])))
            },
            finishReason: .toolCalls
        )
        let overModel = MockLanguageModel(replies: [.step(seventeenCalls)])
        let overAgent = try ToolLoopAgent(model: overModel, tools: [makeSpyTool(overBudgetTool)])
        let overReply = try await overAgent.generate(prompt: "x")
        #expect(overBudgetTool.inputs.isEmpty)
        #expect(overReply.finishReason == .toolLimit)
        #expect(overReply.pendingToolCalls.count == 17)
        #expect(overReply.steps.count == 1)
        #expect(overReply.conversation.messages == [.user("x")])
    }

    @Test func customStopConditionEvaluatesBeforeDispatch() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", text: "thinking")),
            .step(ModelStep(text: "never reached")),
        ])
        let recorder = SnapshotRecorder()
        let agent = try ToolLoopAgent(
            model: model,
            tools: [makeSpyTool(spy)],
            stopWhen: .custom { snapshot in
                recorder.record(snapshot)
                return snapshot.pendingToolCalls.contains { $0.name == "lookup_airport" }
            }
        )
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.isEmpty)
        #expect(reply.finishReason == .stopCondition)
        #expect(reply.pendingToolCalls.map(\.callID) == ["c1"])
        #expect(reply.text == "thinking")
        #expect(reply.steps.count == 1)
        #expect(reply.usage.isEmpty == false || reply.usage == .none)
        #expect(model.callCount == 1)
        let snapshot = try #require(recorder.first)
        #expect(snapshot.stepCount == 1)
        #expect(snapshot.text == "thinking")
        #expect(snapshot.pendingToolCalls.count == 1)
        #expect(snapshot.totalToolProposals == 1)
        #expect(snapshot.finishReason == .toolCalls)
    }

    @Test func customStopConditionEvaluatesAfterCompletedToolBatch() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", text: "used tool")),
            .step(ModelStep(text: "never reached")),
        ])
        let recorder = SnapshotRecorder()
        let agent = try ToolLoopAgent(
            model: model,
            tools: [makeSpyTool(spy)],
            stopWhen: .custom { snapshot in
                recorder.record(snapshot)
                return snapshot.pendingToolCalls.isEmpty && !snapshot.toolResults.isEmpty
            }
        )
        let reply = try await agent.generate(prompt: "x")
        #expect(spy.inputs.count == 1)
        #expect(reply.finishReason == .stopCondition)
        #expect(reply.pendingToolCalls.isEmpty)
        #expect(reply.steps.count == 1)
        #expect(reply.steps[0].toolResults.count == 1)
        #expect(reply.conversation.messages.count == 3)
        #expect(model.callCount == 1)
        #expect(recorder.snapshots.count == 2)
        #expect(recorder.snapshots[0].pendingToolCalls.count == 1)
        #expect(recorder.snapshots[1].pendingToolCalls.isEmpty)
        #expect(recorder.snapshots[1].toolResults.count == 1)
        #expect(recorder.snapshots[1].text == "used tool")
    }

    @Test func naturalTextStopIgnoresStopCondition() async throws {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "done"))])
        let agent = try ToolLoopAgent(model: model, stopWhen: .stepCount(1))
        let reply = try await agent.generate(prompt: "x")
        #expect(reply.finishReason == .stop)
        #expect(reply.pendingToolCalls.isEmpty)
    }

    @Test func anyStopConditionCombinesBranches() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [.step(toolCallStep(callID: "c1"))])
        let agent = try ToolLoopAgent(
            model: model,
            tools: [makeSpyTool(spy)],
            stopWhen: .any([.custom { _ in true }, .stepCount(4)])
        )
        let reply = try await agent.generate(prompt: "x")
        #expect(reply.finishReason == .stopCondition)
        #expect(reply.pendingToolCalls.count == 1)
    }

    @Test func initializationValidationRejectsDuplicatesInvalidSchemasConditionsAndRuntime() async {
        let model = MockLanguageModel(replies: [])
        let toolA = makeLookupTool()
        let duplicate = await expectThrown { try ToolLoopAgent(model: model, tools: [toolA, toolA]) }
        expectAIError(duplicate, kind: .configuration)

        let badSchemaTool = tool(
            "bad",
            description: "Bad schema.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string(minLength: 3, maxLength: 1))])
        ) { input, _ in Airport(city: input.code) }
        let invalidSchema = await expectThrown { try ToolLoopAgent(model: model, tools: [badSchemaTool]) }
        expectAIError(invalidSchema, kind: .configuration)

        let zeroSteps = await expectThrown { try ToolLoopAgent(model: model, stopWhen: .stepCount(0)) }
        expectAIError(zeroSteps, kind: .configuration)
        let tooManySteps = await expectThrown { try ToolLoopAgent(model: model, stopWhen: .stepCount(9)) }
        expectAIError(tooManySteps, kind: .configuration)
        let emptyAny = await expectThrown { try ToolLoopAgent(model: model, stopWhen: .any([])) }
        expectAIError(emptyAny, kind: .configuration)

        let badTimeout = await expectThrown { try ToolLoopAgent(model: model, runtime: AIRuntime(timeout: .zero)) }
        expectAIError(badTimeout, kind: .configuration)
        let badRetry = await expectThrown { try ToolLoopAgent(model: model, runtime: AIRuntime(retry: .init(maxRetries: -1))) }
        expectAIError(badRetry, kind: .configuration)

        let duplicateFree = await expectThrown {
            try await generateText(model: model, prompt: "x", tools: [toolA, toolA])
        }
        expectAIError(duplicateFree, kind: .configuration)
        #expect(model.callCount == 0)
    }

    @Test func streamingToolLoopEmitsOrderedEvents() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .text("Calling tool."),
                    .toolCall(ToolCall(callID: "c1", name: "lookup_airport", arguments: .object(["code": .string("SFO")]))),
                ],
                finishReason: .toolCalls,
                usage: TokenUsage(inputTokens: 4, outputTokens: 2)
            )),
            .step(ModelStep(text: "San Francisco.", finishReason: .stop, usage: TokenUsage(inputTokens: 6, outputTokens: 2))),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let run = agent.stream(prompt: "Which city?")
        defer { run.cancel() }
        var eventNames: [String] = []
        var lastResult: GenerationResult<String>?
        var toolResultEvent: ToolResult?
        var deltas: [String] = []
        for try await event in run {
            switch event {
            case .stepStarted(let number):
                eventNames.append("stepStarted(\(number))")
            case .textDelta(let delta):
                eventNames.append("textDelta")
                deltas.append(delta)
            case .textSnapshot:
                eventNames.append("textSnapshot")
            case .toolInputStarted(let started):
                eventNames.append("toolInputStarted(\(started.callID),\(started.name))")
            case .toolInputDelta(let delta):
                eventNames.append("toolInputDelta(\(delta.callID))")
                #expect(delta.delta.contains("SFO"))
            case .toolCall(let call):
                eventNames.append("toolCall(\(call.callID))")
            case .toolResult(let result):
                eventNames.append("toolResult(\(result.callID))")
                toolResultEvent = result
            case .stepFinished(let step):
                eventNames.append("stepFinished(\(step.number))")
            case .partial:
                eventNames.append("partial")
            case .finish(let result):
                eventNames.append("finish")
                lastResult = result
            }
        }
        #expect(eventNames == [
            "stepStarted(1)",
            "textDelta",
            "toolInputStarted(c1,lookup_airport)",
            "toolInputDelta(c1)",
            "toolCall(c1)",
            "toolResult(c1)",
            "stepFinished(1)",
            "stepStarted(2)",
            "textDelta",
            "stepFinished(2)",
            "finish",
        ])
        #expect(deltas == ["Calling tool.", "San Francisco."])
        #expect(toolResultEvent?.outcome == .success(.object(["city": .string("San Francisco")])))
        let result = try #require(lastResult)
        #expect(result.text == "San Francisco.")
        #expect(result.steps.count == 2)
        #expect(result.steps[0].text == "Calling tool.")
        #expect(result.steps[1].text == "San Francisco.")
        #expect(spy.inputs.count == 1)
        #expect(result.usage == TokenUsage(inputTokens: 10, outputTokens: 4))
        #expect(result.finishReason == .stop)
    }

    @Test func streamingToolLoopValidationFailureEmitsFailureToolResult() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "bad", code: "LAX")),
            .step(ModelStep(text: "sorry")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let run = agent.stream(prompt: "x")
        defer { run.cancel() }
        var failureEvents: [ToolResult] = []
        var final: GenerationResult<String>?
        for try await event in run {
            switch event {
            case .toolResult(let result):
                failureEvents.append(result)
            case .finish(let result):
                final = result
            default:
                break
            }
        }
        #expect(spy.inputs.isEmpty)
        #expect(failureEvents.count == 1)
        #expect(failureEvents.first?.failure?.code == .invalidInput)
        #expect(final?.text == "sorry")
    }

    @Test func partialToolInputFragmentsNeverDispatchTools() async throws {
        let spy = ToolSpy()
        let model = ClosureLanguageModel(
            generate: { _ in throw AIError(kind: .configuration, message: "unused") },
            stream: { _ in
                ModelStepStream { continuation in
                    continuation.yield(.toolInputStarted(ToolInputStarted(callID: "c1", name: "lookup_airport")))
                    continuation.yield(.toolInputDelta(ToolInputDelta(callID: "c1", delta: #"{"code":"SFO"}"#)))
                    continuation.finish(throwing: AIError(kind: .providerRejected, message: "stream broke"))
                }
            }
        )
        let agent = try ToolLoopAgent(
            model: model,
            tools: [makeSpyTool(spy)],
            runtime: AIRuntime(retry: .none)
        )
        let stream = agent.stream(prompt: "x")
        defer { stream.cancel() }
        var eventNames: [String] = []
        var thrown: (any Error)?
        do {
            for try await event in stream {
                switch event {
                case .toolInputStarted: eventNames.append("toolInputStarted")
                case .toolInputDelta: eventNames.append("toolInputDelta")
                case .toolCall: eventNames.append("toolCall")
                case .toolResult: eventNames.append("toolResult")
                case .finish: eventNames.append("finish")
                default: break
                }
            }
        } catch {
            thrown = error
        }
        expectAIError(thrown, kind: .providerRejected)
        #expect(eventNames == ["toolInputStarted", "toolInputDelta"])
        #expect(spy.inputs.isEmpty)
    }

    @Test func runSnapshotUsageAndToolResultsAreReadOnlyViews() async throws {
        let spy = ToolSpy()
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", usage: TokenUsage(inputTokens: 2, outputTokens: 1))),
            .step(ModelStep(text: "final", usage: TokenUsage(inputTokens: 3, outputTokens: 1))),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)])
        let reply = try await agent.generate(prompt: "x")
        let snapshot = RunSnapshot(
            steps: reply.steps,
            pendingToolCalls: [],
            totalToolProposals: 1,
            usage: reply.usage
        )
        #expect(snapshot.stepCount == 2)
        #expect(snapshot.text == "final")
        #expect(snapshot.toolResults.count == 1)
        #expect(snapshot.usage == TokenUsage(inputTokens: 5, outputTokens: 2))
        #expect(snapshot.finishReason == .stop)
    }

    @Test func telemetryReportsToolTimingWithoutArgumentsOrResults() async throws {
        let recorder = TelemetryRecorder()
        let spy = ToolSpy()
        let runtime = AIRuntime(telemetry: recorder.sink)
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "SFO")),
            .step(ModelStep(text: "San Francisco")),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)], runtime: runtime)
        let reply = try await agent.generate(prompt: "secret prompt")
        let events = recorder.events
        let toolStart = try #require(events.first(where: { $0.name == "tool.start" }))
        let toolFinish = try #require(events.first(where: { $0.name == "tool.finish" }))
        #expect(toolStart.runID == reply.runID)
        #expect(toolStart.callID == "c1")
        #expect(toolStart.toolName == "lookup_airport")
        #expect(toolStart.step == 1)
        #expect(toolFinish.callID == "c1")
        #expect(toolFinish.status == .success)
        #expect(toolFinish.duration != nil)
        for event in events {
            let dumped = String(describing: event)
            #expect(!dumped.contains("SFO"))
            #expect(!dumped.contains("San Francisco"))
            #expect(!dumped.contains("secret prompt"))
        }
    }

    @Test func nativeToolCallingRejectsExplicitStopWhenBeforeStarting() async throws {
        let airport = makeLookupTool()
        let native = RecordingNativeToolModel(step: ModelStep(text: "done"))
        let generateError = await expectThrown {
            try await generateText(
                model: native,
                prompt: "Which city?",
                tools: [airport],
                stopWhen: .stepCount(2)
            )
        }
        expectAIError(generateError, kind: .unsupportedCapability)
        #expect(native.requests.isEmpty)
        #expect(native.toolNames.isEmpty)

        let streamNative = RecordingNativeToolModel(step: ModelStep(text: "done"))
        var streamError: (any Error)?
        do {
            for try await _ in streamText(
                model: streamNative,
                prompt: "Which city?",
                tools: [airport],
                stopWhen: .stepCount(2)
            ) {}
        } catch {
            streamError = error
        }
        expectAIError(streamError, kind: .unsupportedCapability)
        #expect(streamNative.requests.isEmpty)
        #expect(streamNative.toolNames.isEmpty)

        // stopWhen with a native model but no tools does not invoke the native tool path.
        let plain = RecordingNativeToolModel(step: ModelStep(text: "done"))
        let result = try await generateText(model: plain, prompt: "Hi", stopWhen: .stepCount(2))
        #expect(result.text == "done")
    }

    @Test func incompleteStepsNeverDispatchToolCallsInGenerateOrStream() async throws {
        for finishReason in [FinishReason.length, .contentFilter, .refusal] {
            let spy = ToolSpy()
            let step = ModelStep(
                parts: [.toolCall(ToolCall(callID: "call_1", name: "lookup_airport", arguments: .object(["code": .string("SFO")])) )],
                finishReason: finishReason
            )
            let generateModel = MockLanguageModel(replies: [.step(step)])
            let generateError = await expectThrown {
                try await generateText(
                    model: generateModel,
                    prompt: "x",
                    tools: [makeSpyTool(spy)],
                    runtime: AIRuntime(retry: .none)
                )
            }
            expectAIError(generateError, kind: .malformedProtocol)
            #expect(spy.inputs.isEmpty)

            let streamModel = MockLanguageModel(replies: [.step(step)])
            var streamError: (any Error)?
            var sawToolResult = false
            do {
                for try await event in streamText(
                    model: streamModel,
                    prompt: "x",
                    tools: [makeSpyTool(spy)],
                    runtime: AIRuntime(retry: .none)
                ) {
                    if case .toolResult = event { sawToolResult = true }
                }
            } catch {
                streamError = error
            }
            expectAIError(streamError, kind: .malformedProtocol)
            #expect(spy.inputs.isEmpty)
            #expect(!sawToolResult)
        }
    }
}

final class SnapshotRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RunSnapshot] = []

    var snapshots: [RunSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var first: RunSnapshot? {
        snapshots.first
    }

    func record(_ snapshot: RunSnapshot) {
        lock.lock()
        storage.append(snapshot)
        lock.unlock()
    }

    private struct DatedToolInput: Codable, Sendable {
        let due: Date
    }

    private struct DatedToolOutput: Codable, Sendable {
        let due: Date
    }

    @Test func toolInputAndOutputEncodeDatesAsISO8601Strings() async throws {
        actor Recorder {
            private(set) var dates: [Date] = []
            func record(_ date: Date) { dates.append(date) }
        }
        let recorder = Recorder()
        let datedTool = tool(
            "schedule",
            description: "Record a due date.",
            input: DatedToolInput.self,
            schema: .object(["due": .required(.string(format: .dateTime))])
        ) { input, _ in
            await recorder.record(input.due)
            return DatedToolOutput(due: input.due)
        }
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [.toolCall(ToolCall(
                    callID: "call_date",
                    name: "schedule",
                    arguments: .object(["due": .string("2026-12-15T09:30:00Z")])
                ))],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "Scheduled.", finishReason: .stop)),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [datedTool])
        let result = try await agent.generate(prompt: "Schedule it.")
        #expect(result.text == "Scheduled.")
        let expected = Date(timeIntervalSince1970: 1_797_327_000)
        #expect(await recorder.dates == [expected])
        let outcome = try #require(result.steps.first?.toolResults.first?.outcome)
        #expect(outcome == .success(.object(["due": .string("2026-12-15T09:30:00Z")])))

        let badModel = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [.toolCall(ToolCall(
                    callID: "call_bad_date",
                    name: "schedule",
                    arguments: .object(["due": .number(1_797_327_000)])
                ))],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "Done.", finishReason: .stop)),
        ])
        let badAgent = try ToolLoopAgent(model: badModel, tools: [datedTool])
        let badResult = try await badAgent.generate(prompt: "Schedule it.")
        #expect(badResult.steps.first?.toolResults.first?.failure?.code == .invalidInput)
        #expect(await recorder.dates == [expected])
    }

    @Test func nativeToolCallingModelReceivesExecutableToolsFromRunner() async throws {
        let spy = ToolSpy()
        let airport = makeSpyTool(spy)
        let native = RecordingNativeToolModel(
            step: ModelStep(text: "San Francisco.", finishReason: .stop),
            delta: "San Francisco."
        )
        let result = try await generateText(model: native, prompt: "Which city?", tools: [airport])
        #expect(result.text == "San Francisco.")
        #expect(result.steps.count == 1)
        #expect(native.toolNames == [["lookup_airport"]])
        #expect(native.requests.first?.tools == [airport.descriptor])
        #expect(spy.inputs.isEmpty)

        let stream = streamText(model: native, prompt: "Again?", tools: [airport])
        defer { stream.cancel() }
        var text = ""
        var finish: GenerationResult<String>?
        for try await event in stream {
            switch event {
            case .textDelta(let delta):
                text += delta
            case .finish(let result):
                finish = result
            default:
                break
            }
        }
        #expect(text == "San Francisco.")
        #expect(finish?.text == "San Francisco.")
        #expect(native.toolNames == [["lookup_airport"], ["lookup_airport"]])
        #expect(spy.inputs.isEmpty)

        let plain = try await generateText(model: native, prompt: "No tools.")
        #expect(plain.text == "San Francisco.")
        #expect(native.toolNames.count == 2)
    }

    @Test func nativeToolCallingModelCannotReturnUnexecutedToolCalls() async throws {
        let spy = ToolSpy()
        let airport = makeSpyTool(spy)
        let toolStep = toolCallStep(callID: "call_1")
        let native = RecordingNativeToolModel(step: toolStep)
        let error = await expectThrown {
            try await generateText(model: native, prompt: "x", tools: [airport])
        }
        expectAIError(error, kind: .malformedProtocol)
        #expect(spy.inputs.isEmpty)

        let nativeForStream = RecordingNativeToolModel(step: toolStep)
        let stream = streamText(model: nativeForStream, prompt: "x", tools: [airport])
        defer { stream.cancel() }
        var streamError: (any Error)?
        do {
            for try await _ in stream {}
        } catch {
            streamError = error
        }
        expectAIError(streamError, kind: .malformedProtocol)
        #expect(spy.inputs.isEmpty)
    }
}
