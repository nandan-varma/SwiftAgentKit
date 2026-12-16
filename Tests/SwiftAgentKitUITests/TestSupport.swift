import Foundation
import SwiftAgentKit
import Testing

/// A controllable streaming model for deterministic UI tests.
final class GatedLanguageModel: LanguageModel, @unchecked Sendable {
    let identity = ModelIdentity(providerID: "gated", modelID: "gated-model")
    let capabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true)

    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation?
    private var streamCountValue = 0
    private var requestsValue: [ModelRequest] = []

    var streamCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return streamCountValue
    }

    var requests: [ModelRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requestsValue
    }

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        throw AIError(kind: .configuration, message: "GatedLanguageModel only supports streaming.")
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        lock.lock()
        requestsValue.append(request)
        streamCountValue += 1
        lock.unlock()
        return ModelStepStream { [weak self] continuation in
            guard let self else {
                continuation.finish(throwing: AIError(kind: .configuration, message: "Test model was released."))
                return
            }
            self.lock.lock()
            self.continuation = continuation
            self.lock.unlock()
        }
    }

    /// Yields one raw model stream event from the test.
    func yield(_ event: ModelStreamEvent) {
        lock.lock()
        let current = continuation
        lock.unlock()
        _ = current?.yield(event)
    }

    /// Finishes the current stream successfully.
    func finish() {
        lock.lock()
        let current = continuation
        lock.unlock()
        current?.finish()
    }

    /// Finishes the current stream with an error.
    func fail(_ error: AIError) {
        lock.lock()
        let current = continuation
        lock.unlock()
        current?.finish(throwing: error)
    }
}

/// A thread-safe invocation counter for tool closures.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

struct AirportInput: Codable, Sendable {
    let code: String
}

struct Airport: Codable, Sendable {
    let city: String
}

/// Waits until a condition becomes true, failing the test after a short deadline.
@MainActor
func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(2),
    _ condition: () -> Bool
) async {
    let deadline = ContinuousClock().now + timeout
    while !condition() {
        if ContinuousClock().now > deadline {
            Issue.record("Timed out waiting for \(description).")
            return
        }
        try? await Task.sleep(for: .milliseconds(1))
    }
}
