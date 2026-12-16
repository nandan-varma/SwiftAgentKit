import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SwiftAgentKit

/// A deterministic monotonic clock and cooperative sleeper for timeout and backoff tests.
final class TestClock: RuntimeTimeSource, @unchecked Sendable {
    private struct Sleeper {
        let id: Int
        let deadline: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var current: UInt64 = 0
    private var nextID = 0
    private var sleepers: [Sleeper] = []
    private var cancelledIDs = Set<Int>()
    private var sleeperWaiters: [CheckedContinuation<Void, Never>] = []

    func nowNanoseconds() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func sleep(for duration: Duration) async throws {
        let nanoseconds = Self.nanoseconds(duration)
        if nanoseconds == 0 {
            try Task.checkCancellation()
            return
        }
        let id: Int
        let deadline: UInt64
        (id, deadline) = withLock {
            let assignedID = nextID
            nextID += 1
            let sum = current.addingReportingOverflow(nanoseconds)
            return (assignedID, sum.overflow ? UInt64.max : sum.partialValue)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let action: SleepRegistration = withLock {
                    if cancelledIDs.remove(id) != nil || Task.isCancelled {
                        return .cancel
                    }
                    if current >= deadline {
                        return .resume
                    }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    let waiters = sleeperWaiters
                    sleeperWaiters.removeAll()
                    return .wait(waiters)
                }
                switch action {
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                case .resume:
                    continuation.resume()
                case .wait(let waiters):
                    for waiter in waiters {
                        waiter.resume()
                    }
                }
            }
        } onCancel: {
            let sleeper: Sleeper? = withLock {
                if let index = sleepers.firstIndex(where: { $0.id == id }) {
                    return sleepers.remove(at: index)
                }
                cancelledIDs.insert(id)
                return nil
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }

    private enum SleepRegistration {
        case cancel
        case resume
        case wait([CheckedContinuation<Void, Never>])
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var pendingSleeperCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sleepers.count
    }

    func advance(by duration: Duration) {
        let nanoseconds = Self.nanoseconds(duration)
        lock.lock()
        let sum = current.addingReportingOverflow(nanoseconds)
        current = sum.overflow ? UInt64.max : sum.partialValue
        var due: [Sleeper] = []
        var remaining: [Sleeper] = []
        for sleeper in sleepers {
            if sleeper.deadline <= current {
                due.append(sleeper)
            } else {
                remaining.append(sleeper)
            }
        }
        sleepers = remaining
        lock.unlock()
        for sleeper in due {
            sleeper.continuation.resume()
        }
    }

    func waitForSleeper() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !sleepers.isEmpty {
                lock.unlock()
                continuation.resume()
            } else {
                sleeperWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        guard components.seconds >= 0 else { return 0 }
        let seconds = UInt64(components.seconds).multipliedReportingOverflow(by: 1_000_000_000)
        if seconds.overflow { return UInt64.max }
        let atto = components.attoseconds > 0 ? UInt64(components.attoseconds / 1_000_000_000) : 0
        let total = seconds.partialValue.addingReportingOverflow(atto)
        return total.overflow ? UInt64.max : total.partialValue
    }
}

/// A one-way async signal used to coordinate cancellation tests without sleeping.
final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var triggered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func trigger() {
        lock.lock()
        triggered = true
        let current = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in current {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if triggered {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

/// A thread-safe telemetry recorder.
final class TelemetryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TelemetryEvent] = []

    var events: [TelemetryEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var sink: TelemetrySink {
        { [self] event in
            lock.lock()
            storage.append(event)
            lock.unlock()
        }
    }

    func names() -> [String] {
        events.map(\.name)
    }
}

/// A test embedding model with configurable behavior.
struct TestEmbeddingModel: EmbeddingModel {
    let identity: ModelIdentity
    let batchLimit: Int
    let handler: @Sendable ([String]) async throws -> EmbeddingBatch

    init(
        identity: ModelIdentity = ModelIdentity(providerID: "test", modelID: "embed"),
        batchLimit: Int = 2,
        handler: @escaping @Sendable ([String]) async throws -> EmbeddingBatch
    ) {
        self.identity = identity
        self.batchLimit = batchLimit
        self.handler = handler
    }

    func embed(_ values: [String]) async throws -> EmbeddingBatch {
        try await handler(values)
    }
}

/// A closure-backed language model for tests that need signals or custom streaming behavior.
struct ClosureLanguageModel: LanguageModel {
    let identity: ModelIdentity
    let capabilities: ModelCapabilities
    let generateHandler: @Sendable (ModelRequest) async throws -> ModelStep
    let streamHandler: @Sendable (ModelRequest) -> ModelStepStream

    init(
        identity: ModelIdentity = ModelIdentity(providerID: "test", modelID: "closure"),
        capabilities: ModelCapabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true),
        generate: @escaping @Sendable (ModelRequest) async throws -> ModelStep,
        stream: @escaping @Sendable (ModelRequest) -> ModelStepStream
    ) {
        self.identity = identity
        self.capabilities = capabilities
        self.generateHandler = generate
        self.streamHandler = stream
    }

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        try await generateHandler(request)
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        streamHandler(request)
    }
}

/// Runs an async expectation and returns the thrown error, failing the test on success.
func expectThrown<T>(_ operation: () async throws -> T, sourceLocation: SourceLocation = #_sourceLocation) async -> (any Error)? {
    do {
        _ = try await operation()
        Issue.record("Expected an error to be thrown.", sourceLocation: sourceLocation)
        return nil
    } catch {
        return error
    }
}

/// Asserts that an error is an ``AIError`` with the requested kind.
func expectAIError(
    _ error: (any Error)?,
    kind: AIError.Kind,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard let aiError = error as? AIError else {
        Issue.record("Expected AIError but received \(String(describing: error)).", sourceLocation: sourceLocation)
        return
    }
    #expect(aiError.kind == kind, "Expected kind \(kind) but received \(aiError.kind): \(aiError.message)", sourceLocation: sourceLocation)
}

func expectCancellation(_ error: (any Error)?, sourceLocation: SourceLocation = #_sourceLocation) {
    if !(error is CancellationError) {
        Issue.record("Expected CancellationError but received \(String(describing: error)).", sourceLocation: sourceLocation)
    }
}

/// An ephemeral URLSession configuration that intercepts requests with ``StubURLProtocol``.
func stubURLSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
}

/// URLProtocol stub used for offline HTTP transport tests.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        var statusCode: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var chunks: [Data] = []
        var error: (any Error)?

        init(statusCode: Int = 200, headers: [String: String] = ["Content-Type": "application/json"], chunks: [Data] = [], error: (any Error)? = nil) {
            self.statusCode = statusCode
            self.headers = headers
            self.chunks = chunks
            self.error = error
        }
    }

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (URLRequest) throws -> Stub)?
        private var recorded: [URLRequest] = []

        func set(_ handler: @escaping @Sendable (URLRequest) throws -> Stub) {
            lock.lock()
            self.handler = handler
            recorded.removeAll()
            lock.unlock()
        }

        func next(for request: URLRequest) throws -> Stub {
            lock.lock()
            recorded.append(request)
            let handler = self.handler
            lock.unlock()
            guard let handler else {
                throw AIError(kind: .configuration, message: "No StubURLProtocol handler installed.")
            }
            return try handler(request)
        }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    private static let store = Store()

    static func install(_ handler: @escaping @Sendable (URLRequest) throws -> Stub) {
        store.set(handler)
    }

    static var recordedRequests: [URLRequest] {
        store.requests
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            let stub = try Self.store.next(for: request)
            if let error = stub.error {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            guard let url = request.url,
                  let response = HTTPURLResponse(
                    url: url,
                    statusCode: stub.statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: stub.headers
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in stub.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

struct AirportInput: Codable, Sendable, Equatable {
    let code: String
}

struct Airport: Codable, Sendable, Equatable {
    let city: String
}

func makeLookupTool() -> Tool {
    tool(
        "lookup_airport",
        description: "Look up the city for SFO or JFK.",
        input: AirportInput.self,
        schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
    ) { input, _ in
        Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
    }
}
