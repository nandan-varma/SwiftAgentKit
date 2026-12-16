import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("streamText")
struct StreamTests {
    @Test func isColdAndSingleConsumer() async throws {
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: "hello", finishReason: .stop, usage: TokenUsage(inputTokens: 2, outputTokens: 1)))
        ])
        let stream = streamText(model: model, prompt: "hi")
        #expect(model.callCount == 0)
        #expect(model.recordedRequests.isEmpty)

        var events: [StreamEvent<String>] = []
        for try await event in stream {
            events.append(event)
        }
        #expect(model.callCount == 1)
        #expect(events.count == 4)
        guard case .stepStarted(let number) = events[0] else {
            Issue.record("Expected stepStarted first.")
            return
        }
        #expect(number == 1)
        guard case .textDelta(let delta) = events[1] else {
            Issue.record("Expected textDelta second.")
            return
        }
        #expect(delta == "hello")
        guard case .stepFinished(let step) = events[2] else {
            Issue.record("Expected stepFinished third.")
            return
        }
        #expect(step.number == 1)
        guard case .finish(let result) = events[3] else {
            Issue.record("Expected finish last.")
            return
        }
        #expect(result.output == "hello")
        #expect(result.finishReason == .stop)
        #expect(result.usage == TokenUsage(inputTokens: 2, outputTokens: 1))

        var secondIterator = stream.makeAsyncIterator()
        let error = await expectThrown { try await secondIterator.next() }
        expectAIError(error, kind: .streamConsumed)
        stream.cancel()
        #expect(model.callCount == 1)
    }

    @Test func emitsTextDeltasAndSnapshotsWithAuthoritativeTerminalStep() async throws {
        let terminal = ModelStep(
            parts: [.text("Hello!"), .text(" Welcome")],
            finishReason: .stop,
            usage: TokenUsage(inputTokens: 3, outputTokens: 4)
        )
        let model = MockLanguageModel(replies: [
            .stream([
                .textDelta("Hel"),
                .textDelta("lo"),
                .textSnapshot("Hello!"),
                .finish(terminal),
            ])
        ])
        let stream = streamText(model: model, prompt: "greet")
        defer { stream.cancel() }
        var names: [String] = []
        var snapshots: [String] = []
        var deltas: [String] = []
        var final: GenerationResult<String>?
        for try await event in stream {
            switch event {
            case .stepStarted: names.append("stepStarted")
            case .textDelta(let delta):
                names.append("textDelta")
                deltas.append(delta)
            case .textSnapshot(let snapshot):
                names.append("textSnapshot")
                snapshots.append(snapshot)
            case .stepFinished:
                names.append("stepFinished")
            case .finish(let result):
                names.append("finish")
                final = result
            default: names.append("other")
            }
        }
        #expect(names == ["stepStarted", "textDelta", "textDelta", "textSnapshot", "stepFinished", "finish"])
        #expect(deltas == ["Hel", "lo"])
        #expect(snapshots == ["Hello!"])
        let result = try #require(final)
        #expect(result.text == "Hello! Welcome")
        #expect(result.output == "Hello! Welcome")
        #expect(result.conversation.messages.last?.role == .assistant)
        #expect(result.conversation.messages.last?.text == "Hello! Welcome")
    }

    @Test func streamsStructuredPartialSnapshotsAndValidatedFinalObject() async throws {
        let json = #"{"title":"Pancakes","ingredients":["flour","milk"]}"#
        let terminal = ModelStep(text: json, finishReason: .stop)
        let model = MockLanguageModel(replies: [
            .stream([
                .textDelta(#"{"title":"Panc"#),
                .textDelta(#"akes","ingredients":["flour""#),
                .textDelta(#","milk"]}"#),
                .finish(terminal),
            ])
        ])
        let stream = streamText(model: model, prompt: "recipe", output: makeRecipeOutput())
        defer { stream.cancel() }
        var partials: [JSONValue] = []
        var final: GenerationResult<Recipe>?
        for try await event in stream {
            switch event {
            case .partial(let snapshot):
                partials.append(snapshot)
            case .finish(let result):
                final = result
            default:
                break
            }
        }
        #expect(partials == [
            .object(["title": .string("Pancakes")]),
            .object([
                "title": .string("Pancakes"),
                "ingredients": .array([.string("flour"), .string("milk")]),
            ]),
        ])
        let result = try #require(final)
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk"]))
        #expect(result.text == json)
    }

    @Test func structuredSnapshotRevisionResetsPartialScanner() async throws {
        let json = #"{"title":"A","ingredients":[]}"#
        let model = MockLanguageModel(replies: [
            .stream([
                .textDelta(#"{"title":"Broken"#),
                .textSnapshot(json),
                .finish(ModelStep(text: json)),
            ])
        ])
        let stream = streamText(model: model, prompt: "x", output: makeRecipeOutput())
        defer { stream.cancel() }
        var partials: [JSONValue] = []
        var final: GenerationResult<Recipe>?
        for try await event in stream {
            switch event {
            case .partial(let snapshot):
                partials.append(snapshot)
            case .finish(let result):
                final = result
            default:
                break
            }
        }
        #expect(partials.last == .object([
            "title": .string("A"),
            "ingredients": .array([]),
        ]))
        #expect(final?.output.title == "A")
    }

    @Test func structuredStreamingFailureEmitsNoFinish() async throws {
        let badJSON = #"{"title":"A","ingredients":"flour"}"#
        let model = MockLanguageModel(replies: [
            .stream([
                .textDelta(badJSON),
                .finish(ModelStep(text: badJSON)),
            ])
        ])
        let stream = streamText(model: model, prompt: "x", output: makeRecipeOutput())
        defer { stream.cancel() }
        var sawFinish = false
        var partials = 0
        var thrown: (any Error)?
        do {
            for try await event in stream {
                switch event {
                case .partial:
                    partials += 1
                case .finish:
                    sawFinish = true
                default:
                    break
                }
            }
        } catch {
            thrown = error
        }
        expectAIError(thrown, kind: .schema)
        #expect(!sawFinish)
        #expect(partials >= 1)
    }

    @Test func refusalAndTruncationInStructuredStreamThrow() async {
        let refusalModel = MockLanguageModel(replies: [
            .stream([.finish(ModelStep(text: "{}", finishReason: .refusal))])
        ])
        let refusal = await expectThrown {
            for try await _ in streamText(model: refusalModel, prompt: "x", output: makeRecipeOutput()) {}
        }
        expectAIError(refusal, kind: .refusal)

        let truncatedModel = MockLanguageModel(replies: [
            .stream([.textDelta(#"{"title":"#), .finish(ModelStep(text: #"{"title":"#, finishReason: .length))])
        ])
        let truncated = await expectThrown {
            for try await _ in streamText(model: truncatedModel, prompt: "x", output: makeRecipeOutput()) {}
        }
        expectAIError(truncated, kind: .incompleteObject)
    }

    @Test func cancelBeforeIterationNeverStartsWork() async {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "never"))])
        let stream = streamText(model: model, prompt: "x")
        stream.cancel()
        var iterator = stream.makeAsyncIterator()
        let error = await expectThrown { try await iterator.next() }
        expectCancellation(error)
        #expect(model.callCount == 0)
    }

    @Test func explicitCancelDuringStreamThrowsCancellationAndPropagatesCleanup() async throws {
        let started = Signal()
        let firstDelta = Signal()
        let terminated = Signal()
        let model = ClosureLanguageModel(
            generate: { _ in throw AIError(kind: .configuration, message: "generate not used") },
            stream: { _ in
                ModelStepStream { continuation in
                    let task = Task {
                        continuation.yield(.textDelta("first"))
                        started.trigger()
                        try? await Task.sleep(for: .seconds(60))
                        continuation.yield(.finish(ModelStep(text: "late")))
                        continuation.finish()
                    }
                    continuation.onTermination = { @Sendable _ in
                        terminated.trigger()
                        task.cancel()
                    }
                }
            }
        )
        let stream = streamText(model: model, prompt: "x")
        let consumer = Task<([StreamEvent<String>], (any Error)?), Never> {
            var events: [StreamEvent<String>] = []
            do {
                for try await event in stream {
                    events.append(event)
                    if case .textDelta = event {
                        firstDelta.trigger()
                    }
                }
                return (events, nil)
            } catch {
                return (events, error)
            }
        }
        await firstDelta.wait()
        stream.cancel()
        let (events, error) = await consumer.value
        expectCancellation(error)
        #expect(!events.contains { if case .finish = $0 { return true } else { return false } })
        await terminated.wait()
        _ = started
    }

    @Test func cancellingConsumerTaskThrowsCancellation() async throws {
        let terminated = Signal()
        let model = ClosureLanguageModel(
            generate: { _ in throw AIError(kind: .configuration, message: "generate not used") },
            stream: { _ in
                ModelStepStream { continuation in
                    let task = Task {
                        continuation.yield(.textDelta("first"))
                        do {
                            try await Task.sleep(for: .seconds(60))
                        } catch {
                            continuation.finish(throwing: CancellationError())
                            return
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { @Sendable _ in
                        terminated.trigger()
                        task.cancel()
                    }
                }
            }
        )
        let stream = streamText(model: model, prompt: "x")
        let first = Signal()
        let consumer = Task<([StreamEvent<String>], (any Error)?), Never> {
            var events: [StreamEvent<String>] = []
            do {
                for try await event in stream {
                    events.append(event)
                    if case .textDelta = event {
                        first.trigger()
                    }
                }
                return (events, nil)
            } catch {
                return (events, error)
            }
        }
        await first.wait()
        consumer.cancel()
        let (events, error) = await consumer.value
        expectCancellation(error)
        #expect(!events.contains { if case .finish = $0 { return true } else { return false } })
        await terminated.wait()
    }

    @Test func earlyBreakWithExplicitCancelCleansUpProducer() async throws {
        let first = Signal()
        let terminated = Signal()
        let model = ClosureLanguageModel(
            generate: { _ in throw AIError(kind: .configuration, message: "unused") },
            stream: { _ in
                ModelStepStream { continuation in
                    let task = Task {
                        continuation.yield(.textDelta("first"))
                        continuation.yield(.textDelta("second"))
                        try? await Task.sleep(for: .seconds(60))
                        continuation.yield(.finish(ModelStep(text: "late")))
                        continuation.finish()
                    }
                    continuation.onTermination = { @Sendable _ in
                        terminated.trigger()
                        task.cancel()
                    }
                }
            }
        )
        let stream = streamText(model: model, prompt: "x")
        var received: [String] = []
        for try await event in stream {
            if case .textDelta(let delta) = event {
                first.trigger()
                received.append(delta)
                break
            }
        }
        stream.cancel()
        await first.wait()
        await terminated.wait()
        #expect(received == ["first"])
    }

    @Test func structuredStreamingHandlesUnicodeAndEscapedStrings() async throws {
        let json = #"{"title":"Café 😀","ingredients":["crème"]}"#
        let model = MockLanguageModel(replies: [
            .stream([
                .textDelta(#"{"title":"Café "#),
                .textDelta(#"😀","ingredients":["crème"]}"#),
                .finish(ModelStep(text: json)),
            ])
        ])
        let stream = streamText(model: model, prompt: "x", output: makeRecipeOutput())
        defer { stream.cancel() }
        var final: GenerationResult<Recipe>?
        for try await event in stream {
            if case .finish(let result) = event {
                final = result
            }
        }
        #expect(final?.output == Recipe(title: "Café 😀", ingredients: ["crème"]))
    }

    @Test func slowConsumerOverflowFailsWithStreamCapacity() async throws {
        var explicitEvents: [ModelStreamEvent] = []
        for index in 0..<500 {
            explicitEvents.append(.textDelta("x\(index)"))
        }
        explicitEvents.append(.finish(ModelStep(text: "done")))
        let model = MockLanguageModel(replies: [.stream(explicitEvents)])
        let stream = streamText(model: model, prompt: "x")
        defer { stream.cancel() }
        var iterator = stream.makeAsyncIterator()
        try await Task.sleep(for: .milliseconds(80))
        var thrown: (any Error)?
        var finishCount = 0
        do {
            while let event = try await iterator.next() {
                if case .finish = event {
                    finishCount += 1
                }
            }
        } catch {
            thrown = error
        }
        expectAIError(thrown, kind: .streamCapacity)
        #expect(finishCount == 0)
    }

    @Test func retriesStreamOnlyBeforeAnyEventIsExposed() async throws {
        let clock = TestClock()
        let transportError = AIError(kind: .transport, message: "reset")
        let runtime = AIRuntime(
            retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none),
            timeSource: clock,
            jitter: { 1.0 }
        )
        let model = MockLanguageModel(replies: [
            .stream([], failAfterWith: transportError),
            .stream([.textDelta("ok"), .finish(ModelStep(text: "ok"))]),
        ])
        let stream = streamText(model: model, prompt: "x", runtime: runtime)
        defer { stream.cancel() }
        var texts: [String] = []
        var final: GenerationResult<String>?
        for try await event in stream {
            switch event {
            case .textDelta(let delta):
                texts.append(delta)
            case .finish(let result):
                final = result
            default:
                break
            }
        }
        #expect(texts == ["ok"])
        #expect(final?.text == "ok")
        #expect(model.callCount == 2)

        let exposedModel = MockLanguageModel(replies: [
            .stream([.textDelta("partial")], failAfterWith: transportError),
            .stream([.textDelta("should not happen"), .finish(ModelStep(text: "no"))]),
        ])
        let exposedStream = streamText(model: exposedModel, prompt: "x", runtime: runtime)
        defer { exposedStream.cancel() }
        var events: [StreamEvent<String>] = []
        var thrown: (any Error)?
        do {
            for try await event in exposedStream {
                events.append(event)
            }
        } catch {
            thrown = error
        }
        expectAIError(thrown, kind: .transport)
        #expect(exposedModel.callCount == 1)
        #expect(events.contains { if case .textDelta("partial") = $0 { return true } else { return false } })
        #expect(!events.contains { if case .finish = $0 { return true } else { return false } })
    }

    @Test func missingTerminalFinishAndTrailingEventsAreProtocolErrors() async {
        let truncatedModel = MockLanguageModel(replies: [
            .stream([.textDelta("partial")])
        ])
        let truncated = await expectThrown {
            for try await _ in streamText(model: truncatedModel, prompt: "x") {}
        }
        expectAIError(truncated, kind: .malformedProtocol)

        let lateModel = MockLanguageModel(replies: [
            .stream([
                .finish(ModelStep(text: "done")),
                .textDelta("late"),
            ])
        ])
        let late = await expectThrown {
            for try await _ in streamText(model: lateModel, prompt: "x") {}
        }
        expectAIError(late, kind: .malformedProtocol)

        let streamingOff = MockLanguageModel(
            capabilities: ModelCapabilities(streaming: false, tools: true, structuredOutput: true),
            replies: [.step(ModelStep(text: "x"))]
        )
        let unsupported = await expectThrown {
            for try await _ in streamText(model: streamingOff, prompt: "x") {}
        }
        expectAIError(unsupported, kind: .unsupportedCapability)
        #expect(streamingOff.callCount == 0)
    }

    @Test func streamMiddlewareWrapsInvocationAndNextIsSingleUse() async throws {
        let syntheticRuntime = AIRuntime(middleware: [.wrapStream { request, next in
            _ = request
            _ = next
            return ModelStepStream { continuation in
                continuation.yield(.textDelta("cached"))
                continuation.yield(.finish(ModelStep(text: "cached")))
                continuation.finish()
            }
        }])
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "live"))])
        var final: GenerationResult<String>?
        for try await event in streamText(model: model, prompt: "x", runtime: syntheticRuntime) {
            if case .finish(let result) = event {
                final = result
            }
        }
        #expect(final?.text == "cached")
        #expect(model.callCount == 0)

        let doubleNextRuntime = AIRuntime(middleware: [.wrapStream { request, next in
            _ = next(request)
            return next(request)
        }])
        let doubleModel = MockLanguageModel(replies: [.step(ModelStep(text: "one"))])
        let error = await expectThrown {
            for try await _ in streamText(model: doubleModel, prompt: "x", runtime: doubleNextRuntime) {}
        }
        expectAIError(error, kind: .configuration)
    }

    @Test func middlewareStreamEmittingAfterFinishIsRejected() async {
        let runtime = AIRuntime(middleware: [.wrapStream { _, _ in
            ModelStepStream { continuation in
                continuation.yield(.finish(ModelStep(text: "done")))
                continuation.yield(.textDelta("extra"))
                continuation.finish()
            }
        }])
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "live"))])
        var sawFinishEvent = false
        var thrown: (any Error)?
        do {
            for try await event in streamText(model: model, prompt: "x", runtime: runtime) {
                if case .finish = event {
                    sawFinishEvent = true
                }
            }
        } catch {
            thrown = error
        }
        expectAIError(thrown, kind: .malformedProtocol)
        #expect(!sawFinishEvent)
    }

    @Test func streamConfigurationErrorsSurfaceOnIteration() async {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "never"))])
        let tools = [makeLookupTool(), makeLookupTool()]
        let error = await expectThrown {
            for try await _ in streamText(model: model, prompt: "x", tools: tools) {}
        }
        expectAIError(error, kind: .configuration)
        #expect(model.callCount == 0)

        let stopError = await expectThrown {
            for try await _ in streamText(model: model, prompt: "x", stopWhen: .stepCount(0)) {}
        }
        expectAIError(stopError, kind: .configuration)
        #expect(model.callCount == 0)
    }
}