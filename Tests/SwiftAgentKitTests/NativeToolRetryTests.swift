import Foundation
import Testing
@testable import SwiftAgentKit

private final class DefaultDenyNativeTestModel: NativeToolCallingModel, @unchecked Sendable {
    let identity = ModelIdentity(providerID: "native", modelID: "default-deny")
    let capabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: false)
    private let lock = NSLock()
    private var generateCount = 0
    private var streamCount = 0

    var generateCalls: Int { lock.lock(); defer { lock.unlock() }; return generateCount }
    var streamCalls: Int { lock.lock(); defer { lock.unlock() }; return streamCount }

    private func recordGenerate() {
        lock.lock()
        generateCount += 1
        lock.unlock()
    }

    private func recordStream() {
        lock.lock()
        streamCount += 1
        lock.unlock()
    }

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        ModelStep(text: "plain")
    }

    func generate(_ request: ModelRequest, tools: [Tool]) async throws -> ModelStep {
        recordGenerate()
        throw AIError(kind: .providerStatus(500), message: "transient", retryable: true)
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        ModelStepStream { continuation in
            continuation.yield(.finish(ModelStep(text: "plain")))
            continuation.finish()
        }
    }

    func stream(_ request: ModelRequest, tools: [Tool]) -> ModelStepStream {
        recordStream()
        return ModelStepStream { continuation in
            continuation.finish(throwing: AIError(kind: .providerStatus(500), message: "transient", retryable: true))
        }
    }
}

private final class ProvenNoToolNativeTestModel: NativeToolCallingModel, @unchecked Sendable {
    let identity = ModelIdentity(providerID: "native", modelID: "proven")
    let capabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: false)
    private let lock = NSLock()
    private var generateCount = 0
    private var streamCount = 0

    var generateCalls: Int { lock.lock(); defer { lock.unlock() }; return generateCount }
    var streamCalls: Int { lock.lock(); defer { lock.unlock() }; return streamCount }

    func canRetryNativeInvocation(after error: AIError) -> Bool {
        error.kind == .providerStatus(500)
    }

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        ModelStep(text: "plain")
    }

    private func nextGenerateAttempt() -> Int {
        lock.lock()
        generateCount += 1
        let attempt = generateCount
        lock.unlock()
        return attempt
    }

    private func nextStreamAttempt() -> Int {
        lock.lock()
        streamCount += 1
        let attempt = streamCount
        lock.unlock()
        return attempt
    }

    func generate(_ request: ModelRequest, tools: [Tool]) async throws -> ModelStep {
        let attempt = nextGenerateAttempt()
        if attempt == 1 {
            throw AIError(kind: .providerStatus(500), message: "transient", retryable: true)
        }
        return ModelStep(text: "ok")
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        ModelStepStream { continuation in
            continuation.yield(.finish(ModelStep(text: "plain")))
            continuation.finish()
        }
    }

    func stream(_ request: ModelRequest, tools: [Tool]) -> ModelStepStream {
        let attempt = nextStreamAttempt()
        if attempt == 1 {
            return ModelStepStream { continuation in
                continuation.finish(throwing: AIError(kind: .providerStatus(500), message: "transient", retryable: true))
            }
        }
        return ModelStepStream { continuation in
            continuation.yield(.textDelta("ok"))
            continuation.yield(.finish(ModelStep(text: "ok")))
            continuation.finish()
        }
    }
}

@Suite("Native tool retry policy")
struct NativeToolRetryTests {
    private let retryRuntime = AIRuntime(
        retry: .exponential(maxRetries: 2, initialDelay: .zero, jitter: .none)
    )

    @Test func nativeToolInvocationsAreNotRetriedByDefault() async throws {
        let airport = makeLookupTool()

        let generateModel = DefaultDenyNativeTestModel()
        let generateError = await expectThrown {
            try await generateText(model: generateModel, prompt: "x", tools: [airport], runtime: retryRuntime)
        }
        expectAIError(generateError, kind: .providerStatus(500))
        #expect(generateModel.generateCalls == 1)

        let streamModel = DefaultDenyNativeTestModel()
        let streamError = await expectThrown {
            _ = try await collectStreamEvents(streamText(model: streamModel, prompt: "x", tools: [airport], runtime: retryRuntime))
        }
        expectAIError(streamError, kind: .providerStatus(500))
        #expect(streamModel.streamCalls == 1)
    }

    @Test func nativeToolInvocationsRetryOnlyWhenAdapterProvesNoToolRan() async throws {
        let airport = makeLookupTool()

        let generateModel = ProvenNoToolNativeTestModel()
        let result = try await generateText(model: generateModel, prompt: "x", tools: [airport], runtime: retryRuntime)
        #expect(result.text == "ok")
        #expect(generateModel.generateCalls == 2)

        let streamModel = ProvenNoToolNativeTestModel()
        let events = try await collectStreamEvents(streamText(model: streamModel, prompt: "x", tools: [airport], runtime: retryRuntime))
        let finish = events.compactMap { event -> GenerationResult<String>? in
            if case .finish(let value) = event { return value }
            return nil
        }.first
        #expect(finish?.text == "ok")
        #expect(streamModel.streamCalls == 2)
    }

    @Test func errorContextCopyPreservesRetryabilityAndMetadata() {
        let original = AIError(
            kind: .transport,
            message: "Connection lost.",
            requestID: "req_existing",
            path: "/x",
            issues: [ValidationIssue(pointer: "/x", code: .required)],
            retryAfter: .seconds(3),
            retryable: false
        )
        let copied = original.addingContext(providerID: "provider", modelID: "model", requestID: "req_other")
        #expect(copied.providerID == "provider")
        #expect(copied.modelID == "model")
        #expect(copied.requestID == "req_existing")
        #expect(copied.path == "/x")
        #expect(copied.issues == original.issues)
        #expect(copied.retryAfter == .seconds(3))
        #expect(copied.isRetryable == false)
    }
}

private func collectStreamEvents(_ stream: TextStream) async throws -> [StreamEvent<String>] {
    var events: [StreamEvent<String>] = []
    for try await event in stream {
        events.append(event)
    }
    return events
}
