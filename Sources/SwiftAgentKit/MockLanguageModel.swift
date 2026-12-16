import Foundation

/// A transport-free scripted ``LanguageModel`` for deterministic offline tests.
///
/// Replies are consumed in order for each model invocation. Exhausted scripts fail loudly with
/// a configuration error instead of inventing output. Recorded requests are available for
/// assertions. Default capabilities advertise streaming, tools and structured output so a
/// single mock can exercise every core path.
public struct MockLanguageModel: LanguageModel, Sendable {
    /// One scripted model invocation.
    public struct Reply: Sendable {
        /// Complete step returned by ``LanguageModel/generate(_:)``, and used to derive stream
        /// events when ``events`` is `nil`.
        public var step: ModelStep?
        /// Explicit normalized stream events. Used instead of deriving events from ``step``.
        public var events: [ModelStreamEvent]?
        /// Error thrown by the invocation, after any explicit stream events are emitted.
        public var error: AIError?
        /// Optional delay applied before yielding output or failing.
        public var delay: Duration?

        /// Creates a reply from optional step, explicit events, error and delay.
        public init(
            step: ModelStep? = nil,
            events: [ModelStreamEvent]? = nil,
            error: AIError? = nil,
            delay: Duration? = nil
        ) {
            self.step = step
            self.events = events
            self.error = error
            self.delay = delay
        }

        /// A successful step reply. Streams derive text deltas, tool-input events and a terminal finish.
        ///
        /// - Parameters:
        ///   - step: Complete step to return.
        ///   - delay: Optional delay before producing output.
        public static func step(_ step: ModelStep, delay: Duration? = nil) -> Reply {
            Reply(step: step, delay: delay)
        }

        /// A failing reply for both generate and stream invocations.
        ///
        /// - Parameters:
        ///   - error: Error to throw.
        ///   - delay: Optional delay before throwing.
        public static func failure(_ error: AIError, delay: Duration? = nil) -> Reply {
            Reply(error: error, delay: delay)
        }

        /// An explicit streaming reply that emits events and then optionally throws an error.
        ///
        /// A successful stream reply should end its events with `.finish(step)` and pass a `nil`
        /// error. Passing a non-`nil` error emits the events and then throws.
        ///
        /// - Parameters:
        ///   - events: Normalized events to emit.
        ///   - error: Optional error thrown after emitting events.
        ///   - delay: Optional delay before emitting events.
        public static func stream(_ events: [ModelStreamEvent], failAfterWith error: AIError? = nil, delay: Duration? = nil) -> Reply {
            Reply(events: events, error: error, delay: delay)
        }
    }

    /// Stable identity of the mock model.
    public let identity: ModelIdentity
    /// Capabilities of the mock model.
    public let capabilities: ModelCapabilities
    private let storage: Storage

    /// Creates a scripted mock model.
    ///
    /// - Parameters:
    ///   - identity: Model identity reported to the runner and telemetry.
    ///   - capabilities: Capability set checked by preflight validation.
    ///   - replies: Replies consumed in invocation order.
    ///   - delay: Default delay applied to each reply that does not specify its own delay.
    public init(
        identity: ModelIdentity = ModelIdentity(providerID: "mock", modelID: "mock-model"),
        capabilities: ModelCapabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true),
        replies: [Reply] = [],
        delay: Duration? = nil
    ) {
        self.identity = identity
        self.capabilities = capabilities
        self.storage = Storage(replies: replies, defaultDelay: delay)
    }

    /// Requests received so far, in invocation order.
    public var recordedRequests: [ModelRequest] {
        storage.recordedRequests
    }

    /// Number of invocations made so far.
    public var callCount: Int {
        storage.callCount
    }

    /// Returns the next scripted step, throwing a scripted failure or a configuration error
    /// when the script is exhausted.
    public func generate(_ request: ModelRequest) async throws -> ModelStep {
        let (reply, delay) = try storage.next(request: request)
        if let delay, delay > .zero {
            try await Task.sleep(for: delay)
        }
        if let error = reply.error {
            throw error
        }
        if let step = reply.step {
            return step
        }
        if let events = reply.events, let terminal = events.reversed().compactMap({ event -> ModelStep? in
            if case .finish(let step) = event { return step }
            return nil
        }).first {
            return terminal
        }
        throw AIError(
            kind: .malformedProtocol,
            message: "MockLanguageModel reply has neither a generate step nor a terminal finish event.",
            providerID: identity.providerID,
            modelID: identity.modelID
        )
    }

    /// Creates a stream for the next scripted reply.
    public func stream(_ request: ModelRequest) -> ModelStepStream {
        let identity = self.identity
        let result: Result<(Reply, Duration?), AIError>
        do {
            let next = try storage.next(request: request)
            result = .success(next)
        } catch let error as AIError {
            result = .failure(error)
        } catch {
            result = .failure(AIError(kind: .configuration, message: "MockLanguageModel could not resolve its scripted reply.", providerID: identity.providerID, modelID: identity.modelID))
        }
        return ModelStepStream { continuation in
            let task = Task {
                switch result {
                case .failure(let error):
                    continuation.finish(throwing: error)
                case .success(let (reply, delay)):
                    do {
                        if let delay, delay > .zero {
                            try await Task.sleep(for: delay)
                        }
                        let events: [ModelStreamEvent]
                        if let explicit = reply.events {
                            events = explicit
                        } else if let step = reply.step {
                            events = Self.derivedEvents(from: step)
                        } else {
                            events = []
                        }
                        for event in events {
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            switch continuation.yield(event) {
                            case .enqueued:
                                break
                            case .dropped:
                                throw AIError(
                                    kind: .streamCapacity,
                                    message: "Mock stream buffer overflowed.",
                                    providerID: identity.providerID,
                                    modelID: identity.modelID
                                )
                            case .terminated:
                                return
                            @unknown default:
                                return
                            }
                        }
                        if let error = reply.error {
                            continuation.finish(throwing: error)
                        } else if reply.events == nil && reply.step == nil {
                            continuation.finish(throwing: AIError(
                                kind: .malformedProtocol,
                                message: "MockLanguageModel reply has neither events nor a step.",
                                providerID: identity.providerID,
                                modelID: identity.modelID
                            ))
                        } else {
                            continuation.finish()
                        }
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    private static func derivedEvents(from step: ModelStep) -> [ModelStreamEvent] {
        var events: [ModelStreamEvent] = []
        for part in step.parts {
            switch part {
            case .text(let text):
                if !text.isEmpty {
                    events.append(.textDelta(text))
                }
            case .toolCall(let call):
                events.append(.toolInputStarted(ToolInputStarted(callID: call.callID, name: call.name)))
                if let json = try? call.arguments.encodedString(sortedKeys: true) {
                    events.append(.toolInputDelta(ToolInputDelta(callID: call.callID, delta: json)))
                }
            }
        }
        events.append(.finish(step))
        return events
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private let replies: [Reply]
        private let defaultDelay: Duration?
        private var index = 0
        private var requests: [ModelRequest] = []

        init(replies: [Reply], defaultDelay: Duration?) {
            self.replies = replies
            self.defaultDelay = defaultDelay
        }

        func next(request: ModelRequest) throws -> (Reply, Duration?) {
            lock.lock()
            defer { lock.unlock() }
            requests.append(request)
            guard index < replies.count else {
                throw AIError(
                    kind: .configuration,
                    message: "MockLanguageModel exhausted its \(replies.count) scripted replies at invocation \(index + 1)."
                )
            }
            let reply = replies[index]
            index += 1
            return (reply, reply.delay ?? defaultDelay)
        }

        var recordedRequests: [ModelRequest] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }

        var callCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return index
        }
    }
}