import Foundation

/// A cold, single-consumer stream of normalized run events.
///
/// The first iterator starts the run. A second iterator fails with an ``AIError`` whose kind is
/// ``AIError/Kind/streamConsumed``. Call ``cancel()`` when ending iteration early, for example
/// with `defer { stream.cancel() }`.
public struct OutputStream<Value: Sendable>: AsyncSequence, Sendable {
    /// Element type: normalized ``StreamEvent`` values.
    public typealias Element = StreamEvent<Value>
    private let state: OutputStreamState<Value>

    init(
        producer: @escaping @Sendable (StreamEmit<Value>, StreamCancelToken) async throws -> Void
    ) {
        self.state = OutputStreamState(producer: producer)
    }

    /// Creates an async iterator. The first iterator starts work; later iterators fail explicitly.
    public func makeAsyncIterator() -> AsyncIterator {
        state.makeIterator()
    }

    /// Cancels the run and terminates any pending or future iteration with ``CancellationError``.
    public func cancel() {
        state.cancel()
    }

    /// The iterator type for normalized run events.
    public struct AsyncIterator: AsyncIteratorProtocol {
        enum Mode {
            case fail(any Error)
            case consume(AsyncThrowingStream<StreamEvent<Value>, Error>.AsyncIterator)
        }

        var mode: Mode
        let state: OutputStreamState<Value>

        /// Produces the next event, or `nil` after the single successful finish event.
        public mutating func next() async throws -> StreamEvent<Value>? {
            if Task.isCancelled {
                state.cancel()
                throw CancellationError()
            }
            switch mode {
            case .fail(let error):
                throw error
            case .consume(var iterator):
                let event: StreamEvent<Value>?
                do {
                    event = try await iterator.next()
                } catch {
                    mode = .consume(iterator)
                    if Task.isCancelled {
                        state.cancel()
                        throw CancellationError()
                    }
                    throw error
                }
                mode = .consume(iterator)
                if event == nil && Task.isCancelled {
                    state.cancel()
                    throw CancellationError()
                }
                return event
            }
        }
    }
}

/// The text-output stream specialization returned by ``streamText(model:prompt:messages:conversation:instructions:tools:stopWhen:runtime:)``.
public typealias TextStream = OutputStream<String>

/// A handle the runner uses to cancel the producer task that owns one streamed run.
final class StreamCancelToken: @unchecked Sendable {
    private let action: @Sendable () -> Void

    init(action: @escaping @Sendable () -> Void) {
        self.action = action
    }

    func cancel() {
        action()
    }
}

final class OutputStreamState<Value: Sendable>: @unchecked Sendable {
    typealias Producer = @Sendable (StreamEmit<Value>, StreamCancelToken) async throws -> Void

    private let lock = NSLock()
    private let producer: Producer
    private var iteratorCreated = false
    private var cancelled = false
    private var finished = false
    private var task: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<StreamEvent<Value>, Error>.Continuation?

    init(producer: @escaping Producer) {
        self.producer = producer
    }

    func makeIterator() -> OutputStream<Value>.AsyncIterator {
        lock.lock()
        if iteratorCreated {
            lock.unlock()
            return OutputStream<Value>.AsyncIterator(
                mode: .fail(AIError(kind: .streamConsumed, message: "This stream has already been iterated. Create a new stream instead.")),
                state: self
            )
        }
        iteratorCreated = true
        if cancelled {
            lock.unlock()
            return OutputStream<Value>.AsyncIterator(mode: .fail(CancellationError()), state: self)
        }
        let (stream, continuation) = AsyncThrowingStream<StreamEvent<Value>, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        self.continuation = continuation
        let producer = self.producer
        let task = Task { [self] in
            let emit: StreamEmit<Value> = { event in
                try Self.yield(event, to: continuation)
            }
            let cancelToken = StreamCancelToken { [weak self] in
                self?.cancelProducerTask()
            }
            do {
                try await producer(emit, cancelToken)
                self.finish(error: nil)
            } catch {
                self.finish(error: error)
            }
        }
        self.task = task
        lock.unlock()
        continuation.onTermination = { [weak self] reason in
            if case .cancelled = reason {
                self?.cancel()
            }
        }
        return OutputStream<Value>.AsyncIterator(mode: .consume(stream.makeAsyncIterator()), state: self)
    }

    private static func yield(
        _ event: StreamEvent<Value>,
        to continuation: AsyncThrowingStream<StreamEvent<Value>, Error>.Continuation
    ) throws {
        switch continuation.yield(event) {
        case .enqueued:
            return
        case .dropped:
            throw AIError(kind: .streamCapacity, message: "The stream event buffer overflowed because the consumer was too slow.")
        case .terminated:
            throw CancellationError()
        @unknown default:
            throw CancellationError()
        }
    }

    func cancelProducerTask() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func finish(error: (any Error)?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        self.task = nil
        lock.unlock()
        if let error {
            continuation?.finish(throwing: error)
        } else {
            continuation?.finish()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let task = self.task
        let continuation = self.continuation
        self.task = nil
        self.continuation = nil
        lock.unlock()
        task?.cancel()
        continuation?.finish(throwing: CancellationError())
    }
}

/// Generates a text response from a prompt, message history or portable conversation.
///
/// Pass exactly one of `prompt`, `messages` or `conversation`. Use `instructions` for system
/// or developer instructions. Tools run through the bounded tool loop when registered.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - prompt: A single user prompt.
///   - messages: Portable message history.
///   - conversation: Portable history with an optional same-model continuation envelope.
///   - instructions: Optional system or developer instructions.
///   - tools: Validated tools available to the model.
///   - stopWhen: Optional user stop conditions tightening the default 8-step / 16-proposal budget.
///   - runtime: Retry, timeout, middleware and telemetry configuration.
/// - Returns: The typed generation result with text output.
/// - Throws: ``AIError`` or ``CancellationError``.
public func generateText(
    model: any LanguageModel,
    prompt: String? = nil,
    messages: [ModelMessage]? = nil,
    conversation: Conversation? = nil,
    instructions: String? = nil,
    tools: [Tool] = [],
    stopWhen: StopCondition? = nil,
    runtime: AIRuntime = AIRuntime()
) async throws -> GenerationResult<String> {
    let resolved = try resolveConversation(prompt: prompt, messages: messages, conversation: conversation)
    return try await runGenerate(
        model: model,
        conversation: resolved,
        instructions: instructions,
        tools: tools,
        stopWhen: stopWhen,
        output: Output.text,
        runtime: runtime
    )
}

/// Generates a typed structured output from a prompt, message history or portable conversation.
///
/// The provider must support native schema-constrained generation. The SDK always parses and
/// validates the final JSON and then decodes the requested `Decodable` type.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - prompt: A single user prompt.
///   - messages: Portable message history.
///   - conversation: Portable history with an optional same-model continuation envelope.
///   - instructions: Optional system or developer instructions.
///   - tools: Must be empty; combining tools with structured output is rejected in v2.0.
///   - stopWhen: Optional user stop conditions.
///   - output: Typed output description such as ``Output/object(_:name:schema:)``.
///   - runtime: Retry, timeout, middleware and telemetry configuration.
/// - Returns: The typed generation result.
/// - Throws: ``AIError`` or ``CancellationError``.
public func generateText<O: OutputSpec>(
    model: any LanguageModel,
    prompt: String? = nil,
    messages: [ModelMessage]? = nil,
    conversation: Conversation? = nil,
    instructions: String? = nil,
    tools: [Tool] = [],
    stopWhen: StopCondition? = nil,
    output: O,
    runtime: AIRuntime = AIRuntime()
) async throws -> GenerationResult<O.Value> {
    let resolved = try resolveConversation(prompt: prompt, messages: messages, conversation: conversation)
    return try await runGenerate(
        model: model,
        conversation: resolved,
        instructions: instructions,
        tools: tools,
        stopWhen: stopWhen,
        output: output,
        runtime: runtime
    )
}

/// Streams normalized events for a text response.
///
/// The returned stream is cold and single-consumer: iteration starts the run. Scope the handle
/// with `defer { stream.cancel() }` and cancel explicitly when ending iteration early.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - prompt: A single user prompt.
///   - messages: Portable message history.
///   - conversation: Portable history with an optional same-model continuation envelope.
///   - instructions: Optional system or developer instructions.
///   - tools: Validated tools available to the model.
///   - stopWhen: Optional user stop conditions tightening the default budget.
///   - runtime: Retry, timeout, middleware and telemetry configuration.
/// - Returns: A cold ``TextStream``.
public func streamText(
    model: any LanguageModel,
    prompt: String? = nil,
    messages: [ModelMessage]? = nil,
    conversation: Conversation? = nil,
    instructions: String? = nil,
    tools: [Tool] = [],
    stopWhen: StopCondition? = nil,
    runtime: AIRuntime = AIRuntime()
) -> TextStream {
    OutputStream<String> { emit, cancelToken in
        let resolved = try resolveConversation(prompt: prompt, messages: messages, conversation: conversation)
        try await executeStream(
            model: model,
            conversation: resolved,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            output: Output.text,
            runtime: runtime,
            emit: emit,
            cancelToken: cancelToken
        )
    }
}

/// Streams normalized events for a typed structured output, including partial JSON snapshots.
///
/// Partial snapshots are replaceable previews of complete top-level JSON values seen so far.
/// The terminal `.finish` event carries the validated and decoded value.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - prompt: A single user prompt.
///   - messages: Portable message history.
///   - conversation: Portable history with an optional same-model continuation envelope.
///   - instructions: Optional system or developer instructions.
///   - tools: Must be empty; combining tools with structured output is rejected in v2.0.
///   - stopWhen: Optional user stop conditions.
///   - output: Typed output description.
///   - runtime: Retry, timeout, middleware and telemetry configuration.
/// - Returns: A cold stream of typed events.
public func streamText<O: OutputSpec>(
    model: any LanguageModel,
    prompt: String? = nil,
    messages: [ModelMessage]? = nil,
    conversation: Conversation? = nil,
    instructions: String? = nil,
    tools: [Tool] = [],
    stopWhen: StopCondition? = nil,
    output: O,
    runtime: AIRuntime = AIRuntime()
) -> OutputStream<O.Value> {
    OutputStream<O.Value> { emit, cancelToken in
        let resolved = try resolveConversation(prompt: prompt, messages: messages, conversation: conversation)
        try await executeStream(
            model: model,
            conversation: resolved,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            output: output,
            runtime: runtime,
            emit: emit,
            cancelToken: cancelToken
        )
    }
}

private func runGenerate<O: OutputSpec>(
    model: any LanguageModel,
    conversation: Conversation,
    instructions: String?,
    tools: [Tool],
    stopWhen: StopCondition?,
    output: O,
    runtime: AIRuntime
) async throws -> GenerationResult<O.Value> {
    try validateTools(tools)
    try validateStopCondition(stopWhen)
    try output.validateConfiguration()
    try runtime.validate()
    try Task.checkCancellation()

    let runID = UUID()
    let identity = model.identity
    let startNanos = runtime.timeSource.nowNanoseconds()
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.runStart,
        runID: runID,
        providerID: identity.providerID,
        modelID: identity.modelID
    ))
    let controller = RunTimeoutController(timeout: runtime.timeout, timeSource: runtime.timeSource, initialPhase: .model)
    let operation = Task<GenerationResult<O.Value>, Error> {
        try await executeGenerate(
            model: model,
            conversation: conversation,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            output: output,
            runtime: runtime,
            runID: runID,
            controller: controller
        )
    }
    let timer = controller.startTimer { operation.cancel() }
    defer { timer?.cancel() }
    do {
        let result = try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
        if let timeout = controller.timeoutError {
            throw timeout
        }
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.runFinish,
            runID: runID,
            providerID: identity.providerID,
            modelID: identity.modelID,
            status: .success,
            duration: elapsedDuration(from: startNanos, to: runtime.timeSource.nowNanoseconds()),
            usage: result.usage.isEmpty ? nil : result.usage,
            finishReason: result.finishReason
        ))
        return result
    } catch {
        let mapped = controller.mapCancellationIfNeeded(error)
        let enriched: any Error
        if let aiError = mapped as? AIError {
            enriched = aiError.addingContext(providerID: identity.providerID, modelID: identity.modelID)
        } else {
            enriched = mapped
        }
        let status: TelemetryStatus
        let errorKind: String?
        if let aiError = enriched as? AIError {
            if case .timeout = aiError.kind {
                status = .timeout
            } else {
                status = .failure
            }
            errorKind = aiError.kindLabel
        } else if enriched is CancellationError {
            status = .cancelled
            errorKind = "cancelled"
        } else {
            status = .failure
            errorKind = "unknown"
        }
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.runFinish,
            runID: runID,
            providerID: identity.providerID,
            modelID: identity.modelID,
            status: status,
            duration: elapsedDuration(from: startNanos, to: runtime.timeSource.nowNanoseconds()),
            errorKind: errorKind
        ))
        throw enriched
    }
}