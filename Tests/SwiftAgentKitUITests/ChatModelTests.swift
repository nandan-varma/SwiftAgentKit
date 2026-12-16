import Foundation
import SwiftAgentKit
import SwiftAgentKitUI
import Testing

@MainActor
struct ChatModelTests {
    @Test
    func streamsAssistantReplyAndCommitsConversation() async {
        let mock = MockLanguageModel(replies: [.step(ModelStep(text: "Hello from the mock."))])
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Hi", using: mock)

        #expect(chat.rows.count == 2)
        #expect(chat.rows[0].isUser)
        #expect(chat.rows[0].text == "Hi")
        let assistant = chat.rows[1].assistant
        #expect(assistant?.text == "Hello from the mock.")
        #expect(assistant?.status == .finished(.stop))
        #expect(chat.error == nil)
        #expect(!chat.isStreaming)
        #expect(chat.draft.isEmpty)
        #expect(!chat.canSend)
        #expect(!chat.canRetry)
        #expect(chat.conversation.messages == [.user("Hi"), .assistant("Hello from the mock.")])
        #expect(mock.callCount == 1)
        #expect(mock.recordedRequests.first?.messages == [.user("Hi")])
    }

    @Test
    func continuesExistingConversation() async {
        let history = Conversation(messages: [.user("Hi"), .assistant("Hello")])
        let mock = MockLanguageModel(replies: [.step(ModelStep(text: "Answer"))])
        let chat = ChatModel(conversation: history, renderInterval: .zero)

        await chat.send("Next?", using: mock)

        #expect(mock.recordedRequests.first?.messages == [.user("Hi"), .assistant("Hello"), .user("Next?")])
        #expect(chat.conversation.messages == [.user("Hi"), .assistant("Hello"), .user("Next?"), .assistant("Answer")])
        #expect(chat.rows.count == 2)
        #expect(chat.rows[0].text == "Next?")
    }

    @Test
    func toolLoopProducesOrderedToolRows() async {
        let toolCall = ToolCall(
            callID: "call_1",
            name: "lookup_airport",
            arguments: .object(["code": .string("SFO")])
        )
        let mock = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [.text("Checking."), .toolCall(toolCall)],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "SFO is San Francisco.", finishReason: .stop)),
        ])
        let calls = Counter()
        let airport = tool(
            "lookup_airport",
            description: "Look up the city for an airport code.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
        ) { input, _ in
            calls.increment()
            return Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
        }
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Which city does SFO serve?", using: mock, tools: [airport])

        #expect(calls.count == 1)
        #expect(chat.error == nil)
        #expect(chat.rows.count == 4)
        #expect(chat.rows[0].text == "Which city does SFO serve?")
        #expect(chat.rows[1].assistant?.text == "Checking.")
        #expect(chat.rows[1].assistant?.status == .finished(.toolCalls))
        let activity = chat.rows[2].tool
        #expect(activity?.callID == "call_1")
        #expect(activity?.name == "lookup_airport")
        #expect(activity?.status == .succeeded)
        #expect(chat.rows[3].assistant?.text == "SFO is San Francisco.")
        #expect(chat.rows[3].assistant?.status == .finished(.stop))
        #expect(mock.callCount == 2)
        #expect(mock.recordedRequests[1].tools.map(\.name) == ["lookup_airport"])
        #expect(chat.conversation.messages.count == 4)
        #expect(chat.conversation.messages[1].parts.contains(.toolCall(toolCall)))
    }

    @Test
    func failedToolCallIsShownWithoutPayloads() async {
        let toolCall = ToolCall(
            callID: "call_unknown",
            name: "secret_tool",
            arguments: .object(["token": .string("hunter2")])
        )
        let mock = MockLanguageModel(replies: [
            .step(ModelStep(parts: [.toolCall(toolCall)], finishReason: .toolCalls)),
            .step(ModelStep(text: "Sorry, that tool is unavailable.")),
        ])
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Call the missing tool.", using: mock, tools: [])

        #expect(chat.error == nil)
        #expect(chat.rows.count == 3)
        let activity = chat.rows[1].tool
        #expect(activity?.status.isPending == false)
        if case .failed(let code, let message) = activity?.status {
            #expect(code == .unknownTool)
            #expect(message.contains("secret_tool"))
        } else {
            Issue.record("Expected a failed tool status.")
        }
        #expect(activity?.isFailure == true)
        #expect(chat.rows[2].assistant?.text == "Sorry, that tool is unavailable.")
        let rendered = chat.rows.compactMap(\.text).joined(separator: " ") + String(describing: activity)
        #expect(!rendered.contains("hunter2"))
    }

    @Test
    func pendingToolCallAtStepLimitIsMarkedNotExecuted() async {
        let toolCall = ToolCall(
            callID: "call_pending",
            name: "lookup_airport",
            arguments: .object(["code": .string("SFO")])
        )
        let mock = MockLanguageModel(replies: [
            .step(ModelStep(parts: [.toolCall(toolCall)], finishReason: .toolCalls)),
        ])
        let calls = Counter()
        let airport = tool(
            "lookup_airport",
            description: "Look up the city for an airport code.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { input, _ in
            calls.increment()
            return Airport(city: input.code)
        }
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Which city?", using: mock, tools: [airport], stopWhen: .stepCount(1))

        #expect(calls.count == 0)
        #expect(chat.error == nil)
        #expect(chat.rows.count == 3)
        #expect(chat.rows[0].isUser)
        #expect(chat.rows[1].tool?.status == .notExecuted)
        #expect(chat.rows[2].assistant?.status == .finished(.stepLimit))
        #expect(chat.conversation.messages == [.user("Which city?")])
    }

    @Test
    func errorAfterPartialTextIsReportedSeparately() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task { await chat.send("Hello", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("Partial "))
        await waitUntil("partial text") { chat.rows.last?.text == "Partial " }
        gated.fail(AIError(kind: .providerAuthentication, message: "Invalid API key."))
        await sendTask.value

        let failure = ChatFailure(message: "Invalid API key.", kind: .providerAuthentication)
        #expect(chat.error == failure)
        #expect(chat.rows.count == 2)
        let assistant = chat.rows[1].assistant
        #expect(assistant?.text == "Partial ")
        #expect(assistant?.status == .failed(failure))
        #expect(!chat.isStreaming)
        #expect(chat.conversation.messages.isEmpty)
        #expect(chat.canRetry)
    }

    @Test
    func preflightFailureProducesFailedRowAndRetryRecovers() async {
        let mock = MockLanguageModel(replies: [
            .failure(AIError(kind: .providerAuthentication, message: "Invalid API key.")),
            .step(ModelStep(text: "Recovered.")),
        ])
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Hello", using: mock)

        let failure = ChatFailure(message: "Invalid API key.", kind: .providerAuthentication)
        #expect(chat.error == failure)
        #expect(chat.conversation.messages.isEmpty)
        #expect(chat.canRetry)
        #expect(chat.rows.count == 2)
        #expect(chat.rows[1].assistant?.status == .failed(failure))
        #expect(mock.recordedRequests.first?.messages == [.user("Hello")])

        await chat.retry(using: mock)

        #expect(chat.error == nil)
        #expect(!chat.canRetry)
        #expect(chat.rows.count == 2)
        #expect(chat.rows[0].text == "Hello")
        #expect(chat.rows[1].assistant?.text == "Recovered.")
        #expect(chat.rows[1].assistant?.status == .finished(.stop))
        #expect(chat.conversation.messages == [.user("Hello"), .assistant("Recovered.")])
        #expect(mock.callCount == 2)
        #expect(mock.recordedRequests[1].messages == [.user("Hello")])
    }

    @Test
    func stopCancelsStreamAndKeepsPartialText() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task { await chat.send("Tell me a story", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("Once upon "))
        await waitUntil("partial text") { chat.rows.last?.text == "Once upon " }
        gated.yield(.toolInputStarted(ToolInputStarted(callID: "call_1", name: "lookup_airport")))
        await waitUntil("tool row") { chat.rows.last?.isTool == true }

        chat.stop()
        await sendTask.value

        #expect(chat.error == nil)
        #expect(!chat.isStreaming)
        #expect(chat.conversation.messages.isEmpty)
        #expect(chat.canRetry)
        #expect(chat.rows.count == 3)
        #expect(chat.rows[0].text == "Tell me a story")
        #expect(chat.rows[1].assistant?.text == "Once upon ")
        #expect(chat.rows[1].assistant?.status == .cancelled)
        #expect(chat.rows[2].tool?.status == .notExecuted)
        #expect(gated.streamCount == 1)
        gated.finish()
    }

    @Test
    func cancellingCallingTaskCancelsTurn() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task { await chat.send("Cancel me", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("Part"))
        await waitUntil("partial text") { chat.rows.last?.text == "Part" }
        sendTask.cancel()
        await sendTask.value

        #expect(!chat.isStreaming)
        #expect(chat.error == nil)
        #expect(chat.rows.count == 2)
        #expect(chat.rows[1].assistant?.text == "Part")
        #expect(chat.rows[1].assistant?.status == .cancelled)
        #expect(chat.conversation.messages.isEmpty)
        gated.finish()
    }

    @Test
    func providerStreamTimeoutIsShownAsErrorNotCancellation() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task {
            await chat.send(
                "Timeout me",
                using: gated,
                runtime: AIRuntime(retry: .none)
            )
        }
        await waitUntil("the stream to start") { gated.streamCount == 1 }
        gated.yield(.textDelta("Partial"))
        await waitUntil("partial text") { chat.rows.last?.text == "Partial" }
        let timeout = AIError(kind: .timeout(.stream), message: "The SSE stream exceeded its idle timeout.")
        gated.fail(timeout)
        await sendTask.value

        #expect(!chat.isStreaming)
        #expect(chat.error?.kind == .timeout(.stream))
        #expect(chat.rows.last?.assistant?.status == .failed(ChatFailure(timeout)))
        #expect(chat.rows.last?.assistant?.status != .cancelled)
        #expect(chat.conversation.messages.isEmpty)
        #expect(chat.canRetry)
    }

    @Test
    func coalescesDeltasOnTheRenderIntervalWithoutDroppingContent() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .milliseconds(5))
        let sendTask = Task { await chat.send("Greet me", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("Hel"))
        await waitUntil("first flushed delta") { chat.rows.last?.text == "Hel" }
        gated.yield(.textDelta("lo, "))
        gated.yield(.textDelta("world"))
        await waitUntil("coalesced deltas") { chat.rows.last?.text == "Hello, world" }
        #expect(chat.isStreaming)

        gated.yield(.finish(ModelStep(text: "Hello, world")))
        gated.finish()
        await sendTask.value

        #expect(chat.rows.count == 2)
        #expect(chat.rows[1].assistant?.text == "Hello, world")
        #expect(chat.rows[1].assistant?.status == .finished(.stop))
        #expect(chat.conversation.messages == [.user("Greet me"), .assistant("Hello, world")])
    }

    @Test
    func pendingDeltasFlushWhenTheTurnFinishes() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .seconds(60))
        let sendTask = Task { await chat.send("Hello", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("A"))
        gated.yield(.textDelta("B"))
        gated.yield(.textDelta("C"))
        gated.yield(.finish(ModelStep(text: "ABC")))
        gated.finish()
        await sendTask.value

        #expect(chat.rows.count == 2)
        #expect(chat.rows[1].assistant?.text == "ABC")
        #expect(chat.conversation.messages == [.user("Hello"), .assistant("ABC")])
    }

    @Test
    func snapshotsReplaceTheCurrentRendering() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task { await chat.send("Hello", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("Hel"))
        await waitUntil("delta") { chat.rows.last?.text == "Hel" }
        gated.yield(.textSnapshot("Hello!"))
        await waitUntil("snapshot") { chat.rows.last?.text == "Hello!" }
        gated.yield(.textDelta(" Done"))
        await waitUntil("delta after snapshot") { chat.rows.last?.text == "Hello! Done" }
        gated.yield(.finish(ModelStep(text: "Hello! Done")))
        gated.finish()
        await sendTask.value

        #expect(chat.rows[1].assistant?.text == "Hello! Done")
        #expect(chat.rows[1].assistant?.status == .finished(.stop))
    }

    @Test
    func assistantRowIdentityIsStableWhileStreaming() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let sendTask = Task { await chat.send("Hello", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }

        gated.yield(.textDelta("A"))
        await waitUntil("first delta") { chat.rows.last?.text == "A" }
        let userID = chat.rows[0].id
        let assistantID = chat.rows[1].id
        gated.yield(.textDelta("B"))
        await waitUntil("second delta") { chat.rows.last?.text == "AB" }
        gated.yield(.finish(ModelStep(text: "AB")))
        gated.finish()
        await sendTask.value

        #expect(chat.rows.count == 2)
        #expect(chat.rows[0].id == userID)
        #expect(chat.rows[1].id == assistantID)
    }

    @Test
    func secondSendWhileStreamingIsIgnored() async {
        let gated = GatedLanguageModel()
        let chat = ChatModel(renderInterval: .zero)
        let first = Task { await chat.send("First", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }
        await waitUntil("turn to start") { chat.isStreaming }

        chat.draft = "Second"
        #expect(!chat.canSend)
        await chat.send(using: gated)

        #expect(gated.streamCount == 1)
        #expect(chat.draft == "Second")
        #expect(chat.rows.count == 1)
        #expect(chat.rows[0].text == "First")

        gated.yield(.finish(ModelStep(text: "One")))
        gated.finish()
        await first.value

        #expect(chat.canSend)
        let second = Task { await chat.send(using: gated) }
        await waitUntil("second stream to start") { gated.streamCount == 2 }
        gated.yield(.finish(ModelStep(text: "Two")))
        gated.finish()
        await second.value
        #expect(!chat.isStreaming)
        #expect(chat.conversation.messages.count == 4)
        #expect(chat.rows.last?.assistant?.text == "Two")
    }

    @Test
    func clearResetsStateAndIsIgnoredWhileStreaming() async {
        let mock = MockLanguageModel(replies: [.step(ModelStep(text: "Done"))])
        let chat = ChatModel(renderInterval: .zero)
        await chat.send("Hello", using: mock)
        #expect(chat.rows.count == 2)

        chat.clear()
        #expect(chat.rows.isEmpty)
        #expect(chat.conversation.messages.isEmpty)
        #expect(chat.error == nil)
        #expect(chat.draft.isEmpty)
        #expect(!chat.canRetry)
        #expect(!chat.canSend)

        let gated = GatedLanguageModel()
        let sendTask = Task { await chat.send("Again", using: gated) }
        await waitUntil("the stream to start") { gated.streamCount == 1 }
        await waitUntil("turn to start") { chat.isStreaming }
        chat.clear()
        #expect(chat.rows.count == 1)
        #expect(chat.isStreaming)
        chat.stop()
        await sendTask.value
        gated.finish()
    }

    @Test
    func blankDraftsAreIgnored() async {
        let mock = MockLanguageModel(replies: [.step(ModelStep(text: "Unused"))])
        let chat = ChatModel(renderInterval: .zero)
        chat.draft = "  \n\t "
        #expect(!chat.canSend)
        await chat.send(using: mock)
        #expect(chat.rows.isEmpty)
        #expect(mock.callCount == 0)
        #expect(chat.draft == "  \n\t ")

        await chat.send("   ", using: mock)
        #expect(chat.rows.isEmpty)
        #expect(mock.callCount == 0)
        #expect(chat.draft == "  \n\t ")
    }

    @Test
    func finishReasonIsPreservedOnTheAssistantRow() async {
        let mock = MockLanguageModel(replies: [.step(ModelStep(text: "Cut off", finishReason: .length))])
        let chat = ChatModel(renderInterval: .zero)

        await chat.send("Write a lot", using: mock)

        #expect(chat.error == nil)
        #expect(chat.rows.count == 2)
        #expect(chat.rows[1].assistant?.text == "Cut off")
        #expect(chat.rows[1].assistant?.status == .finished(.length))
        #expect(chat.conversation.messages == [.user("Write a lot"), .assistant("Cut off")])
    }

    @Test
    func failureMappingKeepsTheSafeErrorMessage() {
        let aiFailure = ChatFailure(AIError(kind: .providerStatus(401), message: "Authentication failed."))
        #expect(aiFailure.message == "Authentication failed.")
        #expect(aiFailure.kind == .providerStatus(401))
        #expect(aiFailure.errorDescription == "Authentication failed.")
        #expect(aiFailure.description == "Authentication failed.")

        let manual = ChatFailure(message: "Try again later.")
        #expect(manual.kind == nil)
        #expect(manual == ChatFailure(message: "Try again later.", kind: nil))
    }
}
