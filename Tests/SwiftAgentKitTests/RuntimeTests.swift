import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("Retries, timeouts and cancellation")
struct RuntimeTests {
    @Test func retryPolicyDelayMath() {
        let policy = RetryPolicy(
            maxRetries: 4,
            initialDelay: .milliseconds(100),
            multiplier: 2,
            maxDelay: .milliseconds(1000),
            jitter: .none
        )
        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        #expect(abs(seconds(policy.delay(forAttempt: 1)) - 0.1) < 0.0001)
        #expect(abs(seconds(policy.delay(forAttempt: 2)) - 0.2) < 0.0001)
        #expect(abs(seconds(policy.delay(forAttempt: 3)) - 0.4) < 0.0001)
        #expect(abs(seconds(policy.delay(forAttempt: 4)) - 0.8) < 0.0001)
        #expect(abs(seconds(policy.delay(forAttempt: 5)) - 1.0) < 0.0001)

        var jittered = policy
        jittered.jitter = .full
        #expect(abs(seconds(jittered.delay(forAttempt: 1, random: 0.5)) - 0.05) < 0.0001)
        #expect(abs(seconds(jittered.delay(forAttempt: 1, random: 2.0)) - 0.1) < 0.0001)
        #expect(abs(seconds(jittered.delay(forAttempt: 1, random: -1.0)) - 0.0) < 0.0001)

        #expect(abs(seconds(jittered.delay(forAttempt: 1, retryAfter: .seconds(5), random: 0.1)) - 5.0) < 0.0001)
        #expect(abs(seconds(jittered.delay(forAttempt: 1, retryAfter: .seconds(5), remaining: .seconds(2))) - 2.0) < 0.0001)
        #expect(RetryPolicy.none.maxRetries == 0)
        #expect(RetryPolicy.exponential(maxRetries: 2).maxRetries == 2)
    }

    @Test func invalidRuntimeConfigurationFailsBeforeModelCall() async {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "never"))])
        let invalidRuntimes: [AIRuntime] = [
            AIRuntime(retry: RetryPolicy(maxRetries: -1)),
            AIRuntime(retry: RetryPolicy(maxRetries: 1, initialDelay: .seconds(-1))),
            AIRuntime(retry: RetryPolicy(maxRetries: 1, initialDelay: .seconds(5), maxDelay: .seconds(1))),
            AIRuntime(retry: RetryPolicy(maxRetries: 1, multiplier: 0.5)),
            AIRuntime(retry: RetryPolicy(maxRetries: 1, multiplier: .nan)),
            AIRuntime(timeout: .zero),
            AIRuntime(timeout: .seconds(-1)),
            AIRuntime(idleTimeout: .zero),
        ]
        for runtime in invalidRuntimes {
            let error = await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) }
            expectAIError(error, kind: .configuration)
        }
        #expect(model.callCount == 0)
    }

    @Test func retriesTransientStatusesAndTransportFailuresThenSucceeds() async throws {
        let statuses = [408, 425, 429, 500, 502, 503, 504, 529]
        for status in statuses {
            let model = MockLanguageModel(replies: [
                .failure(AIError(kind: .providerStatus(status), message: "transient")),
                .step(ModelStep(text: "ok \(status)", usage: TokenUsage(inputTokens: 2, outputTokens: 1))),
            ])
            let runtime = AIRuntime(retry: .exponential(maxRetries: 1, initialDelay: .zero, jitter: .none))
            let result = try await generateText(model: model, prompt: "x", runtime: runtime)
            #expect(result.text == "ok \(status)")
            #expect(result.usage == TokenUsage(inputTokens: 2, outputTokens: 1))
            #expect(model.callCount == 2)
        }
        let transportModel = MockLanguageModel(replies: [
            .failure(AIError(kind: .transport, message: "reset")),
            .step(ModelStep(text: "recovered")),
        ])
        let runtime = AIRuntime(retry: .exponential(maxRetries: 1, initialDelay: .zero, jitter: .none))
        let recovered = try await generateText(model: transportModel, prompt: "x", runtime: runtime)
        #expect(recovered.text == "recovered")
        #expect(transportModel.callCount == 2)
    }

    @Test func defaultPolicyMakesTwoAdditionalAttemptsWithBackoff() async throws {
        let clock = TestClock()
        let recorder = TelemetryRecorder()
        let runtime = AIRuntime(
            retry: .exponential(maxRetries: 2, initialDelay: .milliseconds(500), maxDelay: .seconds(30), jitter: .none),
            telemetry: recorder.sink,
            timeSource: clock,
            jitter: { 1.0 }
        )
        let model = MockLanguageModel(replies: [
            .failure(AIError(kind: .providerStatus(503), message: "busy")),
            .failure(AIError(kind: .providerStatus(503), message: "busy")),
            .failure(AIError(kind: .providerStatus(503), message: "busy")),
        ])
        let task = Task {
            await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) }
        }
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(500))
        await clock.waitForSleeper()
        clock.advance(by: .seconds(1))
        let error = await task.value
        expectAIError(error, kind: .providerStatus(503))
        #expect(model.callCount == 3)
        let attemptStarts = recorder.events.filter { $0.name == "attempt.start" }
        let attemptFinishes = recorder.events.filter { $0.name == "attempt.finish" }
        #expect(attemptStarts.count == 3)
        #expect(attemptFinishes.count == 3)
        #expect(attemptFinishes.allSatisfy { $0.status == .failure })
        let runFinish = try #require(recorder.events.last)
        #expect(runFinish.name == "run.finish")
        #expect(runFinish.status == .failure)
        #expect(runFinish.errorKind == "providerStatus(503)")
    }

    @Test func doesNotRetryAuthenticationValidationOrPermanentProviderErrors() async {
        let errors: [AIError] = [
            AIError(kind: .providerAuthentication, message: "bad key"),
            AIError(kind: .providerQuota, message: "quota"),
            AIError(kind: .providerRejected, message: "bad request"),
            AIError(kind: .configuration, message: "config"),
            AIError(kind: .malformedProtocol, message: "bad"),
            AIError(kind: .providerStatus(400), message: "bad request"),
            AIError(kind: .providerStatus(401), message: "unauthorized"),
            AIError(kind: .providerStatus(403), message: "forbidden"),
        ]
        for error in errors {
            let model = MockLanguageModel(replies: [.failure(error), .step(ModelStep(text: "should not run"))])
            let runtime = AIRuntime(retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none))
            let thrown = await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) }
            expectAIError(thrown, kind: error.kind)
            #expect(model.callCount == 1)
        }
    }

    @Test func providerCanOverrideRetryability() async throws {
        let retryableModel = MockLanguageModel(replies: [
            .failure(AIError(kind: .providerRejected, message: "try again", retryable: true)),
            .step(ModelStep(text: "ok")),
        ])
        let runtime = AIRuntime(retry: .exponential(maxRetries: 1, initialDelay: .zero, jitter: .none))
        let result = try await generateText(model: retryableModel, prompt: "x", runtime: runtime)
        #expect(result.text == "ok")
        #expect(retryableModel.callCount == 2)

        let permanentModel = MockLanguageModel(replies: [
            .failure(AIError(kind: .transport, message: "do not retry", retryable: false)),
            .step(ModelStep(text: "unused")),
        ])
        let thrown = await expectThrown { try await generateText(model: permanentModel, prompt: "x", runtime: runtime) }
        expectAIError(thrown, kind: .transport)
        #expect(permanentModel.callCount == 1)
    }

    @Test func honorsRetryAfterWithFakeClockAndDeterministicJitter() async throws {
        let clock = TestClock()
        let retryAfterRuntime = AIRuntime(
            retry: .exponential(maxRetries: 1, initialDelay: .zero, jitter: .none),
            timeSource: clock,
            jitter: { 1.0 }
        )
        let model = MockLanguageModel(replies: [
            .failure(AIError(kind: .providerStatus(429), message: "slow down", retryAfter: .seconds(5))),
            .step(ModelStep(text: "ok")),
        ])
        let task = Task { try await generateText(model: model, prompt: "x", runtime: retryAfterRuntime) }
        await clock.waitForSleeper()
        clock.advance(by: .seconds(4))
        #expect(model.callCount == 1)
        clock.advance(by: .seconds(1))
        let result = try await task.value
        #expect(result.text == "ok")
        #expect(clock.nowNanoseconds() == 5_000_000_000)

        let jitterClock = TestClock()
        let jitterRuntime = AIRuntime(
            retry: .exponential(maxRetries: 1, initialDelay: .milliseconds(200), jitter: .full),
            timeSource: jitterClock,
            jitter: { 0.25 }
        )
        let jitterModel = MockLanguageModel(replies: [
            .failure(AIError(kind: .transport, message: "reset")),
            .step(ModelStep(text: "ok")),
        ])
        let jitterTask = Task { try await generateText(model: jitterModel, prompt: "x", runtime: jitterRuntime) }
        await jitterClock.waitForSleeper()
        jitterClock.advance(by: .milliseconds(49))
        #expect(jitterModel.callCount == 1)
        jitterClock.advance(by: .milliseconds(1))
        _ = try await jitterTask.value
        #expect(jitterClock.nowNanoseconds() == 50_000_000)
    }

    @Test func capsRetryAfterByDeadlineAndClassifiesBackoffTimeout() async {
        let clock = TestClock()
        let runtime = AIRuntime(
            retry: .exponential(maxRetries: 2, initialDelay: .seconds(1), jitter: .none),
            timeout: .seconds(10),
            timeSource: clock,
            jitter: { 1.0 }
        )
        let model = MockLanguageModel(replies: [
            .failure(AIError(kind: .providerStatus(429), message: "slow down", retryAfter: .seconds(60))),
            .step(ModelStep(text: "unused")),
        ])
        let task = Task { await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) } }
        await clock.waitForSleeper()
        clock.advance(by: .seconds(10))
        let error = await task.value
        expectAIError(error, kind: .timeout(.backoff))
        #expect(model.callCount == 1)
        #expect(!(error is CancellationError))
    }

    @Test func retriesOnlyCurrentStepAndNeverRepeatsTools() async throws {
        let spy = ToolSpy()
        let transportError = AIError(kind: .transport, message: "reset")
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "SFO")),
            .failure(transportError),
            .step(ModelStep(text: "final answer")),
        ])
        let runtime = AIRuntime(retry: .exponential(maxRetries: 1, initialDelay: .zero, jitter: .none))
        let agent = try ToolLoopAgent(model: model, tools: [makeSpyTool(spy)], runtime: runtime)
        let reply = try await agent.generate(prompt: "x")
        #expect(reply.text == "final answer")
        #expect(model.callCount == 3)
        #expect(spy.inputs.count == 1)
        #expect(reply.steps.count == 2)
        #expect(reply.steps[0].toolResults.count == 1)

        let exhaustedSpy = ToolSpy()
        let exhaustedModel = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", code: "SFO")),
            .failure(transportError),
            .failure(transportError),
        ])
        let exhaustedAgent = try ToolLoopAgent(model: exhaustedModel, tools: [makeSpyTool(exhaustedSpy)], runtime: runtime)
        let error = await expectThrown { try await exhaustedAgent.generate(prompt: "x") }
        expectAIError(error, kind: .transport)
        #expect(exhaustedModel.callCount == 3)
        #expect(exhaustedSpy.inputs.count == 1)
    }

    @Test func cancelsDuringBackoffAndPreservesCancellationError() async {
        let clock = TestClock()
        let runtime = AIRuntime(
            retry: .exponential(maxRetries: 2, initialDelay: .seconds(30), jitter: .none),
            timeSource: clock,
            jitter: { 1.0 }
        )
        let model = MockLanguageModel(replies: [
            .failure(AIError(kind: .transport, message: "reset")),
            .step(ModelStep(text: "unused")),
        ])
        let task = Task { await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) } }
        await clock.waitForSleeper()
        task.cancel()
        let error = await task.value
        expectCancellation(error)
        #expect(model.callCount == 1)
    }

    @Test func cancelsDuringModelGeneration() async {
        let started = Signal()
        let recorder = TelemetryRecorder()
        let model = ClosureLanguageModel(
            generate: { _ in
                started.trigger()
                try await Task.sleep(for: .seconds(60))
                return ModelStep(text: "late")
            },
            stream: { _ in ModelStepStream { $0.finish() } }
        )
        let runtime = AIRuntime(telemetry: recorder.sink)
        let task = Task { await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) } }
        await started.wait()
        task.cancel()
        let error = await task.value
        expectCancellation(error)
        let runFinish = recorder.events.last
        #expect(runFinish?.name == "run.finish")
        #expect(runFinish?.status == .cancelled)
    }

    @Test func cancelsDuringToolAndStopsBatch() async throws {
        let started = Signal()
        let secondRan = ToolSpy()
        let slowTool = tool(
            "slow",
            description: "Slow.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ -> Airport in
            started.trigger()
            try await Task.sleep(for: .seconds(60))
            return Airport(city: "never")
        }
        let secondTool = tool(
            "second",
            description: "Second.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { input, context in
            secondRan.record(input, context)
            return Airport(city: input.code)
        }
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(callID: "c1", name: "slow", arguments: .object(["code": .string("SFO")]))),
                    .toolCall(ToolCall(callID: "c2", name: "second", arguments: .object(["code": .string("SFO")]))),
                ],
                finishReason: .toolCalls
            ))
        ])
        let agent = try ToolLoopAgent(model: model, tools: [slowTool, secondTool])
        let task = Task { await expectThrown { try await agent.generate(prompt: "x") } }
        await started.wait()
        task.cancel()
        let error = await task.value
        expectCancellation(error)
        #expect(secondRan.inputs.isEmpty)
    }

    @Test func overallTimeoutDuringModelMapsToModelPhase() async {
        let clock = TestClock()
        let started = Signal()
        let recorder = TelemetryRecorder()
        let model = ClosureLanguageModel(
            generate: { _ in
                started.trigger()
                try await Task.sleep(for: .seconds(60))
                return ModelStep(text: "late")
            },
            stream: { _ in ModelStepStream { $0.finish() } }
        )
        let runtime = AIRuntime(timeout: .seconds(10), telemetry: recorder.sink, timeSource: clock)
        let task = Task { await expectThrown { try await generateText(model: model, prompt: "x", runtime: runtime) } }
        await started.wait()
        clock.advance(by: .seconds(10))
        let error = await task.value
        expectAIError(error, kind: .timeout(.model))
        #expect(!(error is CancellationError))
        #expect(recorder.events.last?.status == .timeout)
    }

    @Test func overallTimeoutDuringToolMapsToToolPhase() async throws {
        let clock = TestClock()
        let started = Signal()
        let recorder = TelemetryRecorder()
        let slowTool = tool(
            "slow",
            description: "Slow.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ -> Airport in
            started.trigger()
            try await Task.sleep(for: .seconds(60))
            return Airport(city: "late")
        }
        let model = MockLanguageModel(replies: [
            .step(toolCallStep(callID: "c1", name: "slow")),
        ])
        let runtime = AIRuntime(timeout: .seconds(5), telemetry: recorder.sink, timeSource: clock)
        let agent = try ToolLoopAgent(model: model, tools: [slowTool], runtime: runtime)
        let task = Task { await expectThrown { try await agent.generate(prompt: "x") } }
        await started.wait()
        clock.advance(by: .seconds(5))
        let error = await task.value
        expectAIError(error, kind: .timeout(.tool))
        let toolFinish = recorder.events.first { $0.name == "tool.finish" }
        #expect(toolFinish?.status == .timeout)
    }

    @Test func overallTimeoutDuringStreamingMapsToStreamPhase() async throws {
        let clock = TestClock()
        let first = Signal()
        let terminated = Signal()
        let model = ClosureLanguageModel(
            generate: { _ in throw AIError(kind: .configuration, message: "unused") },
            stream: { _ in
                ModelStepStream { continuation in
                    let task = Task {
                        continuation.yield(.textDelta("first"))
                        first.trigger()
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
        let runtime = AIRuntime(timeout: .seconds(5), timeSource: clock)
        let stream = streamText(model: model, prompt: "x", runtime: runtime)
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
        clock.advance(by: .seconds(5))
        let (events, error) = await consumer.value
        expectAIError(error, kind: .timeout(.stream))
        #expect(!events.contains { if case .finish = $0 { return true } else { return false } })
        await terminated.wait()
    }

    @Test func streamTimeoutDuringToolTerminatesRunWithoutFinish() async throws {
        let clock = TestClock()
        let started = Signal()
        let slowTool = tool(
            "slow",
            description: "Slow.",
            input: AirportInput.self,
            schema: .object(["code": .required(.string())])
        ) { _, _ -> Airport in
            started.trigger()
            try await Task.sleep(for: .seconds(60))
            return Airport(city: "late")
        }
        let model = MockLanguageModel(replies: [.step(toolCallStep(callID: "c1", name: "slow"))])
        let runtime = AIRuntime(timeout: .seconds(5), timeSource: clock)
        let agent = try ToolLoopAgent(model: model, tools: [slowTool], runtime: runtime)
        let stream = agent.stream(prompt: "x")
        let consumer = Task<([StreamEvent<String>], (any Error)?), Never> {
            var events: [StreamEvent<String>] = []
            do {
                for try await event in stream {
                    events.append(event)
                }
                return (events, nil)
            } catch {
                return (events, error)
            }
        }
        await started.wait()
        clock.advance(by: .seconds(5))
        let (events, error) = await consumer.value
        expectAIError(error, kind: .timeout(.tool))
        #expect(!events.contains { if case .finish = $0 { return true } else { return false } })
        #expect(!events.contains { if case .toolResult = $0 { return true } else { return false } })
    }
}