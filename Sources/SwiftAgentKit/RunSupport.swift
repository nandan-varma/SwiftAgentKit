import Foundation

typealias StreamEmit<Value: Sendable> = @Sendable (StreamEvent<Value>) throws -> Void

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

func resolveConversation(prompt: String?, messages: [ModelMessage]?, conversation: Conversation?) throws -> Conversation {
    let provided = (prompt != nil ? 1 : 0) + (messages != nil ? 1 : 0) + (conversation != nil ? 1 : 0)
    guard provided == 1 else {
        if provided == 0 {
            throw AIError(kind: .configuration, message: "Provide one of prompt, messages or conversation.")
        }
        throw AIError(kind: .configuration, message: "Provide only one of prompt, messages or conversation.")
    }
    if let prompt {
        return Conversation(messages: [.user(prompt)])
    }
    if let messages {
        guard !messages.isEmpty else {
            throw AIError(kind: .configuration, message: "messages must contain at least one message.")
        }
        return Conversation(messages: messages)
    }
    if let conversation {
        guard !conversation.messages.isEmpty else {
            throw AIError(kind: .configuration, message: "conversation must contain at least one message.")
        }
        return conversation
    }
    throw AIError(kind: .configuration, message: "Provide one of prompt, messages or conversation.")
}

func validateTools(_ tools: [Tool]) throws {
    var names = Set<String>()
    for tool in tools {
        guard !tool.name.isEmpty else {
            throw AIError(kind: .configuration, message: "Tool names must not be empty.")
        }
        guard names.insert(tool.name).inserted else {
            throw AIError(kind: .configuration, message: "Duplicate tool name '\(tool.name)'.")
        }
        try tool.schema.validateSchema()
    }
}

func validateStopCondition(_ condition: StopCondition?) throws {
    guard let condition else { return }
    try validateStopConditionNode(condition)
}

private func validateStopConditionNode(_ condition: StopCondition) throws {
    switch condition {
    case .stepCount(let count):
        guard (1...8).contains(count) else {
            throw AIError(kind: .configuration, message: "StopCondition.stepCount must be between 1 and 8; the hard step budget is 8.")
        }
    case .any(let conditions):
        guard !conditions.isEmpty else {
            throw AIError(kind: .configuration, message: "StopCondition.any must contain at least one condition.")
        }
        for child in conditions {
            try validateStopConditionNode(child)
        }
    case .custom:
        break
    }
}

func maxSteps(for condition: StopCondition?) -> Int {
    guard let condition else { return 8 }
    return min(8, minimumStepCount(condition) ?? 8)
}

private func minimumStepCount(_ condition: StopCondition) -> Int? {
    switch condition {
    case .stepCount(let count):
        return count
    case .any(let conditions):
        return conditions.compactMap(minimumStepCount).min()
    case .custom:
        return nil
    }
}

func evaluateCustomStop(_ condition: StopCondition?, snapshot: RunSnapshot) -> FinishReason? {
    guard let condition else { return nil }
    return evaluateCustomStopNode(condition, snapshot: snapshot)
}

private func evaluateCustomStopNode(_ condition: StopCondition, snapshot: RunSnapshot) -> FinishReason? {
    switch condition {
    case .stepCount(let count):
        return snapshot.stepCount >= count ? .stepLimit : nil
    case .custom(let predicate):
        return predicate(snapshot) ? .stopCondition : nil
    case .any(let conditions):
        for child in conditions {
            if let reason = evaluateCustomStopNode(child, snapshot: snapshot) {
                return reason
            }
        }
        return nil
    }
}

func buildBaseRequest(
    model: any LanguageModel,
    conversation: Conversation,
    instructions: String?,
    output: OutputIntent,
    tools: [Tool],
    idleTimeout: Duration?
) throws -> ModelRequest {
    if let continuation = conversation.continuation, !continuation.matches(model.identity) {
        throw AIError(
            kind: .configuration,
            message: "The conversation continuation belongs to \(continuation.providerID)/\(continuation.modelID) and cannot be used with \(model.identity.providerID)/\(model.identity.modelID). Use conversation.portable to switch models.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    if output.isStructured && !tools.isEmpty {
        throw AIError(
            kind: .unsupportedCapability,
            message: "Combining tools with typed structured output is not supported in v2.0.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    if output.isStructured && !model.capabilities.structuredOutput {
        throw AIError(
            kind: .unsupportedCapability,
            message: "Model \(model.identity.modelID) does not support native structured output.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    if !tools.isEmpty && !model.capabilities.tools {
        throw AIError(
            kind: .unsupportedCapability,
            message: "Model \(model.identity.modelID) does not support tools.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    let descriptors = tools.map(\.descriptor)
    let scopedContinuation = conversation.continuation.flatMap { $0.matches(model.identity) ? $0 : nil }
    return ModelRequest(
        messages: conversation.messages,
        instructions: instructions,
        continuation: scopedContinuation,
        output: output,
        tools: descriptors,
        idleTimeout: idleTimeout
    )
}

func transformedRequest(
    _ base: ModelRequest,
    model: any LanguageModel,
    middleware: [Middleware],
    expectedIntent: OutputIntent,
    expectedTools: [ToolDescriptor]
) throws -> ModelRequest {
    var current = base
    for item in middleware {
        if case .transformRequest(let transform) = item {
            do {
                current = try transform(current)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AIError {
                throw error
            } catch {
                throw AIError(kind: .configuration, message: "A middleware request transform failed.")
            }
        }
    }
    guard !current.messages.isEmpty else {
        throw AIError(kind: .configuration, message: "Middleware transformed the request into an empty message list.")
    }
    guard current.output == expectedIntent else {
        throw AIError(kind: .configuration, message: "Middleware must preserve the request output intent.")
    }
    guard current.tools == expectedTools else {
        throw AIError(kind: .configuration, message: "Middleware must preserve registered tool descriptors.")
    }
    if let continuation = current.continuation, !continuation.matches(model.identity) {
        throw AIError(
            kind: .configuration,
            message: "Middleware set a continuation envelope that belongs to another model.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    if current.output.isStructured && !current.tools.isEmpty {
        throw AIError(kind: .unsupportedCapability, message: "Combining tools with typed structured output is not supported in v2.0.")
    }
    if current.output.isStructured && !model.capabilities.structuredOutput {
        throw AIError(kind: .unsupportedCapability, message: "Model \(model.identity.modelID) does not support native structured output.")
    }
    if !current.tools.isEmpty && !model.capabilities.tools {
        throw AIError(kind: .unsupportedCapability, message: "Model \(model.identity.modelID) does not support tools.")
    }
    if let schema = current.output.schema {
        try schema.validateSchema()
    }
    for descriptor in current.tools {
        guard !descriptor.name.isEmpty else {
            throw AIError(kind: .configuration, message: "Tool names must not be empty.")
        }
        try descriptor.schema.validateSchema()
    }
    return current
}

func validateModelStep(
    _ step: ModelStep,
    seenCallIDs: inout Set<String>,
    structured: Bool,
    identity: ModelIdentity
) throws {
    var localIDs = Set<String>()
    let calls = step.toolCalls
    for call in calls {
        guard !call.callID.isEmpty else {
            throw AIError(kind: .malformedProtocol, message: "Model returned a tool call with an empty call ID.", providerID: identity.providerID, modelID: identity.modelID)
        }
        guard localIDs.insert(call.callID).inserted else {
            throw AIError(kind: .malformedProtocol, message: "Model returned duplicate tool call IDs in one step.", providerID: identity.providerID, modelID: identity.modelID)
        }
        guard seenCallIDs.insert(call.callID).inserted else {
            throw AIError(kind: .malformedProtocol, message: "Model reused a tool call ID from an earlier step.", providerID: identity.providerID, modelID: identity.modelID)
        }
        guard !call.name.isEmpty else {
            throw AIError(kind: .malformedProtocol, message: "Model returned a tool call with an empty tool name.", providerID: identity.providerID, modelID: identity.modelID)
        }
    }
    if calls.isEmpty && step.finishReason == .toolCalls {
        throw AIError(kind: .malformedProtocol, message: "Model finished with a tool-call reason but proposed no tool calls.", providerID: identity.providerID, modelID: identity.modelID)
    }
    if !calls.isEmpty {
        switch step.finishReason {
        case .length, .contentFilter, .refusal:
            throw AIError(
                kind: .malformedProtocol,
                message: "Model proposed tool calls during an incomplete step (\(step.finishReason.description)).",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        default:
            break
        }
    }
    if structured && !calls.isEmpty {
        throw AIError(kind: .malformedProtocol, message: "Model proposed tool calls for a structured-output request.", providerID: identity.providerID, modelID: identity.modelID)
    }
}

func assistantContentParts(from parts: [ModelStepPart]) -> [ContentPart] {
    var result: [ContentPart] = []
    for part in parts {
        switch part {
        case .text(let value):
            if !value.isEmpty {
                result.append(.text(value))
            }
        case .toolCall(let call):
            result.append(.toolCall(call))
        }
    }
    return result
}

func emitTelemetry(_ runtime: AIRuntime, _ event: TelemetryEvent) {
    runtime.telemetry?(event)
}

func elapsedDuration(from start: UInt64, to end: UInt64) -> Duration {
    nanosecondsToDuration(end >= start ? end - start : 0)
}

func mapUnknownModelError(_ error: any Error, model: any LanguageModel) -> any Error {
    if let aiError = error as? AIError {
        return aiError
    }
    if error is CancellationError {
        return CancellationError()
    }
    return AIError(
        kind: .transport,
        message: "Model invocation failed.",
        providerID: model.identity.providerID,
        modelID: model.identity.modelID
    )
}

func unknownToolResult(for call: ToolCall) -> ToolResult {
    ToolResult(
        callID: call.callID,
        toolName: call.name,
        outcome: .failure(ToolFailure(code: .unknownTool, message: "Tool '\(call.name)' is not available."))
    )
}

func composeGenerateMiddleware(
    _ middleware: [Middleware],
    base: @escaping @Sendable (ModelRequest) async throws -> ModelStep
) -> @Sendable (ModelRequest) async throws -> ModelStep {
    var wrappers: [@Sendable (ModelRequest, @Sendable (ModelRequest) async throws -> ModelStep) async throws -> ModelStep] = []
    for item in middleware {
        if case .wrapGenerate(let wrapper) = item {
            wrappers.append(wrapper)
        }
    }
    var invoke = base
    for wrapper in wrappers.reversed() {
        let next = invoke
        invoke = { request in
            let once = OnceFlag()
            let nextOnce: @Sendable (ModelRequest) async throws -> ModelStep = { nextRequest in
                guard once.claim() else {
                    throw AIError(kind: .configuration, message: "Middleware called next more than once for one model invocation.")
                }
                return try await next(nextRequest)
            }
            return try await wrapper(request, nextOnce)
        }
    }
    return invoke
}

func composeStreamMiddleware(
    _ middleware: [Middleware],
    base: @escaping @Sendable (ModelRequest) -> ModelStepStream
) -> @Sendable (ModelRequest) -> ModelStepStream {
    var wrappers: [@Sendable (ModelRequest, @Sendable (ModelRequest) -> ModelStepStream) -> ModelStepStream] = []
    for item in middleware {
        if case .wrapStream(let wrapper) = item {
            wrappers.append(wrapper)
        }
    }
    var invoke = base
    for wrapper in wrappers.reversed() {
        let next = invoke
        invoke = { request in
            let once = OnceFlag()
            let nextOnce: @Sendable (ModelRequest) -> ModelStepStream = { nextRequest in
                guard once.claim() else {
                    return ModelStepStream { continuation in
                        continuation.finish(throwing: AIError(kind: .configuration, message: "Middleware called next more than once for one model invocation."))
                    }
                }
                return next(nextRequest)
            }
            return wrapper(request, nextOnce)
        }
    }
    return invoke
}

private func backoffDelay(
    policy: RetryPolicy,
    attempt: Int,
    error: AIError,
    runtime: AIRuntime,
    controller: RunTimeoutController
) async throws {
    controller.setPhase(.backoff)
    try controller.checkCancellation(phase: .backoff)
    let remaining = controller.remaining()
    if let remaining, remaining <= .zero {
        throw controller.markTimedOut()
    }
    let delay = policy.delay(
        forAttempt: attempt,
        retryAfter: error.retryAfter,
        random: runtime.jitter(),
        remaining: remaining
    )
    if delay > .zero {
        do {
            try await runtime.timeSource.sleep(for: delay)
        } catch {
            throw controller.mapCancellationIfNeeded(error)
        }
    }
    try controller.checkCancellation(phase: .backoff)
}

/// Runs one non-streamed model call with retries, middleware and telemetry below the wrapper.
func usesNativeToolCalling(model: any LanguageModel, tools: [Tool]) -> Bool {
    !tools.isEmpty && (model is any NativeToolCallingModel)
}

func validateNativeToolOptions(model: any LanguageModel, tools: [Tool], stopWhen: StopCondition?) throws {
    guard stopWhen != nil, usesNativeToolCalling(model: model, tools: tools) else { return }
    throw AIError(
        kind: .unsupportedCapability,
        message: "stopWhen is not supported with native tool-calling models. Use the provider's native tool-call budget (for Apple Foundation Models, maxToolCalls) instead.",
        providerID: model.identity.providerID,
        modelID: model.identity.modelID
    )
}

func validateNativeToolStep(_ step: ModelStep, model: any LanguageModel) throws {
    guard step.toolCalls.isEmpty else {
        throw AIError(
            kind: .malformedProtocol,
            message: "A native tool-calling model returned tool-call proposals instead of executing registered tools.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
}

private func isRetryAllowed(
    error: AIError,
    model: any LanguageModel,
    tools: [Tool],
    attempt: Int,
    policy: RetryPolicy
) -> Bool {
    guard attempt <= policy.maxRetries, error.isRetryable else { return false }
    if !tools.isEmpty, let native = model as? any NativeToolCallingModel {
        return native.canRetryNativeInvocation(after: error)
    }
    return true
}

func generateModelStep(
    model: any LanguageModel,
    request: ModelRequest,
    tools: [Tool],
    middleware: [Middleware],
    runtime: AIRuntime,
    controller: RunTimeoutController,
    runID: UUID,
    stepNumber: Int
) async throws -> ModelStep {
    let identity = model.identity
    let base: @Sendable (ModelRequest) async throws -> ModelStep = { request in
        let policy = runtime.retry
        var attempt = 0
        while true {
            attempt += 1
            do {
                try controller.checkCancellation(phase: .model)
            } catch {
                throw error
            }
            let attemptStart = runtime.timeSource.nowNanoseconds()
            emitTelemetry(runtime, TelemetryEvent(
                name: TelemetryEvent.Name.attemptStart,
                runID: runID,
                step: stepNumber,
                attempt: attempt,
                providerID: identity.providerID,
                modelID: identity.modelID,
                status: nil
            ))
            do {
                let step: ModelStep
                if !tools.isEmpty, let native = model as? any NativeToolCallingModel {
                    step = try await native.generate(request, tools: tools)
                } else {
                    step = try await model.generate(request)
                }
                try controller.checkCancellation(phase: .model)
                emitTelemetry(runtime, TelemetryEvent(
                    name: TelemetryEvent.Name.attemptFinish,
                    runID: runID,
                    step: stepNumber,
                    attempt: attempt,
                    providerID: identity.providerID,
                    modelID: identity.modelID,
                    status: .success,
                    duration: elapsedDuration(from: attemptStart, to: runtime.timeSource.nowNanoseconds())
                ))
                return step
            } catch {
                let mapped = mapGenerateError(error, model: model, controller: controller)
                emitAttemptFailure(
                    runtime: runtime,
                    runID: runID,
                    stepNumber: stepNumber,
                    attempt: attempt,
                    identity: identity,
                    start: attemptStart,
                    error: mapped
                )
                if let timeout = mapped as? AIError, case .timeout = timeout.kind {
                    throw timeout
                }
                if mapped is CancellationError {
                    throw CancellationError()
                }
                guard let aiError = mapped as? AIError else {
                    throw mapped
                }
                guard isRetryAllowed(error: aiError, model: model, tools: tools, attempt: attempt, policy: policy) else {
                    throw aiError
                }
                do {
                    try await backoffDelay(policy: policy, attempt: attempt, error: aiError, runtime: runtime, controller: controller)
                } catch {
                    throw error
                }
                controller.setPhase(.model)
            }
        }
    }
    let invoke = composeGenerateMiddleware(middleware, base: base)
    do {
        return try await invoke(request)
    } catch {
        if error is CancellationError || controller.timeoutError != nil {
            throw controller.mapCancellationIfNeeded(error)
        }
        if let aiError = error as? AIError {
            throw aiError
        }
        throw AIError(
            kind: .configuration,
            message: "Middleware generation wrapper failed.",
            providerID: identity.providerID,
            modelID: identity.modelID
        )
    }
}

private func mapGenerateError(_ error: any Error, model: any LanguageModel, controller: RunTimeoutController) -> any Error {
    if let timeoutError = controller.timeoutError {
        return timeoutError
    }
    if error is CancellationError || Task.isCancelled {
        return controller.mapCancellationIfNeeded(error)
    }
    return mapUnknownModelError(error, model: model)
}

private func emitAttemptFailure(
    runtime: AIRuntime,
    runID: UUID,
    stepNumber: Int,
    attempt: Int,
    identity: ModelIdentity,
    start: UInt64,
    error: any Error
) {
    let status: TelemetryStatus
    let errorKind: String?
    if let aiError = error as? AIError {
        if case .timeout = aiError.kind {
            status = .timeout
        } else {
            status = .failure
        }
        errorKind = aiError.kindLabel
    } else if error is CancellationError {
        status = .cancelled
        errorKind = "cancelled"
    } else {
        status = .failure
        errorKind = "unknown"
    }
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.attemptFinish,
        runID: runID,
        step: stepNumber,
        attempt: attempt,
        providerID: identity.providerID,
        modelID: identity.modelID,
        status: status,
        duration: elapsedDuration(from: start, to: runtime.timeSource.nowNanoseconds()),
        errorKind: errorKind
    ))
}

/// Creates a normalized stream that retries a model call only before any provider event is exposed.
func makeRetryingModelStream(
    model: any LanguageModel,
    request: ModelRequest,
    tools: [Tool],
    runtime: AIRuntime,
    controller: RunTimeoutController,
    runID: UUID,
    stepNumber: Int
) -> ModelStepStream {
    let identity = model.identity
    return ModelStepStream { continuation in
        let task = Task {
            let policy = runtime.retry
            var attempt = 0
            while true {
                attempt += 1
                if Task.isCancelled {
                    if let timeout = controller.timeoutError {
                        continuation.finish(throwing: timeout)
                    } else {
                        continuation.finish(throwing: CancellationError())
                    }
                    return
                }
                do {
                    try controller.checkCancellation(phase: .model)
                } catch {
                    continuation.finish(throwing: controller.mapCancellationIfNeeded(error))
                    return
                }
                let attemptStart = runtime.timeSource.nowNanoseconds()
                emitTelemetry(runtime, TelemetryEvent(
                    name: TelemetryEvent.Name.attemptStart,
                    runID: runID,
                    step: stepNumber,
                    attempt: attempt,
                    providerID: identity.providerID,
                    modelID: identity.modelID
                ))
                var exposed = false
                do {
                    let stream: ModelStepStream
                    if !tools.isEmpty, let native = model as? any NativeToolCallingModel {
                        stream = native.stream(request, tools: tools)
                    } else {
                        stream = model.stream(request)
                    }
                    var iterator = stream.makeAsyncIterator()
                    controller.setPhase(.stream)
                    while true {
                        let event = try await iterator.next()
                        guard let event else {
                            if let timeout = controller.timeoutError {
                                throw timeout
                            }
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            throw AIError(
                                kind: .malformedProtocol,
                                message: "Model stream ended without a terminal finish event.",
                                providerID: identity.providerID,
                                modelID: identity.modelID
                            )
                        }
                        if case .finish = event {
                            exposed = true
                            let trailing = try await iterator.next()
                            if trailing != nil {
                                throw AIError(
                                    kind: .malformedProtocol,
                                    message: "Model stream emitted an event after its terminal finish event.",
                                    providerID: identity.providerID,
                                    modelID: identity.modelID
                                )
                            }
                            emitTelemetry(runtime, TelemetryEvent(
                                name: TelemetryEvent.Name.attemptFinish,
                                runID: runID,
                                step: stepNumber,
                                attempt: attempt,
                                providerID: identity.providerID,
                                modelID: identity.modelID,
                                status: .success,
                                duration: elapsedDuration(from: attemptStart, to: runtime.timeSource.nowNanoseconds())
                            ))
                            switch continuation.yield(event) {
                            case .enqueued:
                                break
                            case .dropped:
                                continuation.finish(throwing: AIError(kind: .streamCapacity, message: "The model stream event buffer overflowed because the consumer was too slow."))
                            case .terminated:
                                break
                            @unknown default:
                                break
                            }
                            continuation.finish()
                            return
                        }
                        exposed = true
                        switch continuation.yield(event) {
                        case .enqueued:
                            break
                        case .dropped:
                            throw AIError(kind: .streamCapacity, message: "The model stream event buffer overflowed because the consumer was too slow.")
                        case .terminated:
                            throw CancellationError()
                        @unknown default:
                            throw CancellationError()
                        }
                    }
                } catch {
                    let mapped = mapGenerateStreamError(error, model: model, controller: controller)
                    emitAttemptFailure(
                        runtime: runtime,
                        runID: runID,
                        stepNumber: stepNumber,
                        attempt: attempt,
                        identity: identity,
                        start: attemptStart,
                        error: mapped
                    )
                    if let timeout = mapped as? AIError, case .timeout = timeout.kind {
                        continuation.finish(throwing: timeout)
                        return
                    }
                    if mapped is CancellationError {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    guard let aiError = mapped as? AIError else {
                        continuation.finish(throwing: mapped)
                        return
                    }
                    guard !exposed, isRetryAllowed(error: aiError, model: model, tools: tools, attempt: attempt, policy: policy) else {
                        continuation.finish(throwing: aiError)
                        return
                    }
                    do {
                        try await backoffDelay(policy: policy, attempt: attempt, error: aiError, runtime: runtime, controller: controller)
                    } catch {
                        continuation.finish(throwing: controller.mapCancellationIfNeeded(error))
                        return
                    }
                    controller.setPhase(.model)
                }
            }
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
    }
}

private func mapGenerateStreamError(_ error: any Error, model: any LanguageModel, controller: RunTimeoutController) -> any Error {
    if let timeout = controller.timeoutError {
        return timeout
    }
    if error is CancellationError {
        return controller.mapCancellationIfNeeded(error)
    }
    if let aiError = error as? AIError {
        if Task.isCancelled {
            return controller.mapCancellationIfNeeded(CancellationError())
        }
        return aiError
    }
    if Task.isCancelled {
        return controller.mapCancellationIfNeeded(CancellationError())
    }
    return mapUnknownModelError(error, model: model)
}

/// Executes a complete non-streamed run, including the bounded tool loop.
func executeGenerate<O: OutputSpec>(
    model: any LanguageModel,
    conversation inputConversation: Conversation,
    instructions: String?,
    tools: [Tool],
    stopWhen: StopCondition?,
    output: O,
    runtime: AIRuntime,
    runID: UUID,
    controller: RunTimeoutController
) async throws -> GenerationResult<O.Value> {
    try validateTools(tools)
    try validateStopCondition(stopWhen)
    try output.validateConfiguration()
    try runtime.validate()
    try validateNativeToolOptions(model: model, tools: tools, stopWhen: stopWhen)

    let identity = model.identity
    let toolMap = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
    let baseIntent = output.intent
    let expectedTools = tools.map(\.descriptor)
    let stepLimit = maxSteps(for: stopWhen)
    let maxToolProposals = 16

    var conversation = inputConversation
    var steps: [StepResult] = []
    var seenCallIDs = Set<String>()
    var totalProposals = 0
    var stepNumber = 0

    while true {
        stepNumber += 1
        try controller.checkCancellation(phase: .model)
        let stepStart = runtime.timeSource.nowNanoseconds()
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.stepStart,
            runID: runID,
            step: stepNumber,
            providerID: identity.providerID,
            modelID: identity.modelID
        ))

        let baseRequest = try buildBaseRequest(
            model: model,
            conversation: conversation,
            instructions: instructions,
            output: baseIntent,
            tools: tools,
            idleTimeout: runtime.idleTimeout
        )
        let request = try transformedRequest(
            baseRequest,
            model: model,
            middleware: runtime.middleware,
            expectedIntent: baseIntent,
            expectedTools: expectedTools
        )
        let modelStep: ModelStep
        do {
            modelStep = try await generateModelStep(
                model: model,
                request: request,
                tools: tools,
                middleware: runtime.middleware,
                runtime: runtime,
                controller: controller,
                runID: runID,
                stepNumber: stepNumber
            )
        } catch {
            let mapped = controller.mapCancellationIfNeeded(error)
            emitStepFailure(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, error: mapped)
            throw mapped
        }

        do {
            try validateModelStep(modelStep, seenCallIDs: &seenCallIDs, structured: baseIntent.isStructured, identity: identity)
            if usesNativeToolCalling(model: model, tools: tools) {
                try validateNativeToolStep(modelStep, model: model)
            }
        } catch {
            emitStepFailure(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, error: error)
            throw error
        }

        let calls = modelStep.toolCalls
        let stepText = modelStep.text

        if calls.isEmpty {
            let value = try output.decode(text: stepText, finishReason: modelStep.finishReason)
            var finalConversation = conversation
            let assistantParts = assistantContentParts(from: modelStep.parts)
            if !assistantParts.isEmpty {
                finalConversation = finalConversation.appending(ModelMessage(role: .assistant, parts: assistantParts))
            }
            finalConversation.continuation = modelStep.continuation
            let stepResult = StepResult(
                number: stepNumber,
                parts: modelStep.parts,
                toolResults: [],
                finishReason: modelStep.finishReason,
                usage: modelStep.usage
            )
            steps.append(stepResult)
            let usage = TokenUsage.sum(steps.map(\.usage))
            emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)
            return GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: modelStep.finishReason,
                usage: usage,
                steps: steps,
                conversation: finalConversation,
                pendingToolCalls: []
            )
        }

        let pendingStep = StepResult(
            number: stepNumber,
            parts: modelStep.parts,
            toolResults: [],
            finishReason: modelStep.finishReason,
            usage: modelStep.usage
        )
        let preDispatchSnapshot = RunSnapshot(
            steps: steps + [pendingStep],
            pendingToolCalls: calls,
            totalToolProposals: totalProposals + calls.count,
            usage: TokenUsage.sum((steps + [pendingStep]).map(\.usage))
        )
        let preDispatchReason = try evaluatePreDispatchStop(
            stopWhen: stopWhen,
            stepNumber: stepNumber,
            stepLimit: stepLimit,
            totalProposals: totalProposals,
            batchCount: calls.count,
            maxToolProposals: maxToolProposals,
            snapshot: preDispatchSnapshot
        )
        if let reason = preDispatchReason {
            steps.append(pendingStep)
            let usage = preDispatchSnapshot.usage
            emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)
            let value = try output.decode(text: stepText, finishReason: reason)
            return GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: reason,
                usage: usage,
                steps: steps,
                conversation: conversation,
                pendingToolCalls: calls
            )
        }

        var conversationAfterExchange = conversation
        let assistantParts = assistantContentParts(from: modelStep.parts)
        conversationAfterExchange = conversationAfterExchange.appending(ModelMessage(role: .assistant, parts: assistantParts))
        let toolResults = try await executeToolBatch(
            calls: calls,
            toolMap: toolMap,
            runID: runID,
            stepNumber: stepNumber,
            model: model,
            runtime: runtime,
            controller: controller
        )
        conversationAfterExchange = conversationAfterExchange.appending(ModelMessage(role: .user, parts: toolResults.map { .toolResult($0) }))
        conversationAfterExchange.continuation = modelStep.continuation
        conversation = conversationAfterExchange
        totalProposals += calls.count

        let stepResult = StepResult(
            number: stepNumber,
            parts: modelStep.parts,
            toolResults: toolResults,
            finishReason: modelStep.finishReason,
            usage: modelStep.usage
        )
        steps.append(stepResult)
        emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)

        let afterBatchSnapshot = RunSnapshot(
            steps: steps,
            pendingToolCalls: [],
            totalToolProposals: totalProposals,
            usage: TokenUsage.sum(steps.map(\.usage))
        )
        let afterBatchReason: FinishReason?
        if totalProposals >= maxToolProposals {
            afterBatchReason = .toolLimit
        } else {
            afterBatchReason = evaluateCustomStop(stopWhen, snapshot: afterBatchSnapshot)
        }
        if let reason = afterBatchReason {
            let value = try output.decode(text: stepText, finishReason: reason)
            return GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: reason,
                usage: afterBatchSnapshot.usage,
                steps: steps,
                conversation: conversation,
                pendingToolCalls: []
            )
        }
    }
}

/// Executes a streaming run, emitting normalized events ending in exactly one `.finish` on success.
func executeStream<O: OutputSpec>(
    model: any LanguageModel,
    conversation inputConversation: Conversation,
    instructions: String?,
    tools: [Tool],
    stopWhen: StopCondition?,
    output: O,
    runtime: AIRuntime,
    emit: StreamEmit<O.Value>,
    cancelToken: StreamCancelToken
) async throws {
    try validateTools(tools)
    try validateStopCondition(stopWhen)
    try output.validateConfiguration()
    try runtime.validate()
    try validateNativeToolOptions(model: model, tools: tools, stopWhen: stopWhen)
    let runID = UUID()
    let startNanos = runtime.timeSource.nowNanoseconds()
    let identity = model.identity
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.runStart,
        runID: runID,
        providerID: identity.providerID,
        modelID: identity.modelID
    ))
    let controller = RunTimeoutController(timeout: runtime.timeout, timeSource: runtime.timeSource, initialPhase: .model)
    let timer = controller.startTimer { cancelToken.cancel() }
    defer { timer?.cancel() }

    do {
        try await streamLoop(
            model: model,
            conversation: inputConversation,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            output: output,
            runtime: runtime,
            runID: runID,
            controller: controller,
            emit: emit
        )
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.runFinish,
            runID: runID,
            providerID: identity.providerID,
            modelID: identity.modelID,
            status: .success,
            duration: elapsedDuration(from: startNanos, to: runtime.timeSource.nowNanoseconds())
        ))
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

private func streamLoop<O: OutputSpec>(
    model: any LanguageModel,
    conversation inputConversation: Conversation,
    instructions: String?,
    tools: [Tool],
    stopWhen: StopCondition?,
    output: O,
    runtime: AIRuntime,
    runID: UUID,
    controller: RunTimeoutController,
    emit: StreamEmit<O.Value>
) async throws {
    try validateTools(tools)
    try validateStopCondition(stopWhen)
    try output.validateConfiguration()
    try runtime.validate()
    if !model.capabilities.streaming {
        throw AIError(
            kind: .unsupportedCapability,
            message: "Model \(model.identity.modelID) does not support streaming.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }

    let identity = model.identity
    let toolMap = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })
    let baseIntent = output.intent
    let expectedTools = tools.map(\.descriptor)
    let stepLimit = maxSteps(for: stopWhen)
    let maxToolProposals = 16

    var conversation = inputConversation
    var steps: [StepResult] = []
    var seenCallIDs = Set<String>()
    var totalProposals = 0
    var stepNumber = 0

    while true {
        stepNumber += 1
        try controller.checkCancellation(phase: .model)
        try emit(.stepStarted(stepNumber))
        let stepStart = runtime.timeSource.nowNanoseconds()
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.stepStart,
            runID: runID,
            step: stepNumber,
            providerID: identity.providerID,
            modelID: identity.modelID
        ))

        let baseRequest = try buildBaseRequest(
            model: model,
            conversation: conversation,
            instructions: instructions,
            output: baseIntent,
            tools: tools,
            idleTimeout: runtime.idleTimeout
        )
        let request = try transformedRequest(
            baseRequest,
            model: model,
            middleware: runtime.middleware,
            expectedIntent: baseIntent,
            expectedTools: expectedTools
        )
        let currentStepNumber = stepNumber
        let retryingBase: @Sendable (ModelRequest) -> ModelStepStream = { nextRequest in
            makeRetryingModelStream(
                model: model,
                request: nextRequest,
                tools: tools,
                runtime: runtime,
                controller: controller,
                runID: runID,
                stepNumber: currentStepNumber
            )
        }
        let invoke = composeStreamMiddleware(runtime.middleware, base: retryingBase)
        let wrapped = invoke(request)

        var partialScanner = PartialJSONScanner()
        var lastPartial: JSONValue?
        var terminalStep: ModelStep?
        var iterator = wrapped.makeAsyncIterator()
        while true {
            let event: ModelStreamEvent?
            do {
                event = try await iterator.next()
            } catch {
                if let timeout = controller.timeoutError {
                    throw timeout
                }
                if error is CancellationError || Task.isCancelled {
                    throw controller.mapCancellationIfNeeded(CancellationError())
                }
                let mapped = mapUnknownModelError(error, model: model)
                emitStepFailure(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, error: mapped)
                throw mapped
            }
            guard let event else {
                break
            }
            if terminalStep != nil {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Model stream emitted an event after its terminal finish event.",
                    providerID: identity.providerID,
                    modelID: identity.modelID
                )
            }
            switch event {
            case .textDelta(let delta):
                if baseIntent.isStructured {
                    if let snapshot = partialScanner.append(delta), snapshot != lastPartial {
                        lastPartial = snapshot
                        try emit(.partial(snapshot))
                    }
                }
                try emit(.textDelta(delta))
            case .textSnapshot(let text):
                if baseIntent.isStructured {
                    if let snapshot = partialScanner.reset(to: text), snapshot != lastPartial {
                        lastPartial = snapshot
                        try emit(.partial(snapshot))
                    }
                }
                try emit(.textSnapshot(text))
            case .toolInputStarted(let started):
                try emit(.toolInputStarted(started))
            case .toolInputDelta(let delta):
                try emit(.toolInputDelta(delta))
            case .finish(let step):
                terminalStep = step
            }
        }
        if let timeout = controller.timeoutError {
            throw timeout
        }
        if Task.isCancelled {
            throw CancellationError()
        }
        guard let modelStep = terminalStep else {
            let error = AIError(
                kind: .malformedProtocol,
                message: "Model stream ended without a terminal finish event.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
            emitStepFailure(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, error: error)
            throw error
        }
        do {
            try validateModelStep(modelStep, seenCallIDs: &seenCallIDs, structured: baseIntent.isStructured, identity: identity)
            if usesNativeToolCalling(model: model, tools: tools) {
                try validateNativeToolStep(modelStep, model: model)
            }
        } catch {
            emitStepFailure(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, error: error)
            throw error
        }

        let calls = modelStep.toolCalls
        let stepText = modelStep.text

        if calls.isEmpty {
            let value = try output.decode(text: stepText, finishReason: modelStep.finishReason)
            var finalConversation = conversation
            let assistantParts = assistantContentParts(from: modelStep.parts)
            if !assistantParts.isEmpty {
                finalConversation = finalConversation.appending(ModelMessage(role: .assistant, parts: assistantParts))
            }
            finalConversation.continuation = modelStep.continuation
            let stepResult = StepResult(
                number: stepNumber,
                parts: modelStep.parts,
                toolResults: [],
                finishReason: modelStep.finishReason,
                usage: modelStep.usage
            )
            steps.append(stepResult)
            emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)
            try emit(.stepFinished(stepResult))
            let result = GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: modelStep.finishReason,
                usage: TokenUsage.sum(steps.map(\.usage)),
                steps: steps,
                conversation: finalConversation,
                pendingToolCalls: []
            )
            try emit(.finish(result))
            return
        }

        for call in calls {
            try emit(.toolCall(call))
        }

        let pendingStep = StepResult(
            number: stepNumber,
            parts: modelStep.parts,
            toolResults: [],
            finishReason: modelStep.finishReason,
            usage: modelStep.usage
        )
        let preDispatchSnapshot = RunSnapshot(
            steps: steps + [pendingStep],
            pendingToolCalls: calls,
            totalToolProposals: totalProposals + calls.count,
            usage: TokenUsage.sum((steps + [pendingStep]).map(\.usage))
        )
        let preDispatchReason = try evaluatePreDispatchStop(
            stopWhen: stopWhen,
            stepNumber: stepNumber,
            stepLimit: stepLimit,
            totalProposals: totalProposals,
            batchCount: calls.count,
            maxToolProposals: maxToolProposals,
            snapshot: preDispatchSnapshot
        )
        if let reason = preDispatchReason {
            steps.append(pendingStep)
            emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)
            try emit(.stepFinished(pendingStep))
            let value = try output.decode(text: stepText, finishReason: reason)
            let result = GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: reason,
                usage: preDispatchSnapshot.usage,
                steps: steps,
                conversation: conversation,
                pendingToolCalls: calls
            )
            try emit(.finish(result))
            return
        }

        var conversationAfterExchange = conversation
        conversationAfterExchange = conversationAfterExchange.appending(ModelMessage(role: .assistant, parts: assistantContentParts(from: modelStep.parts)))
        let toolResults = try await executeToolBatchStreaming(
            calls: calls,
            toolMap: toolMap,
            runID: runID,
            stepNumber: stepNumber,
            model: model,
            runtime: runtime,
            controller: controller,
            onResult: { result in
                try emit(.toolResult(result))
            }
        )
        conversationAfterExchange = conversationAfterExchange.appending(ModelMessage(role: .user, parts: toolResults.map { .toolResult($0) }))
        conversationAfterExchange.continuation = modelStep.continuation
        conversation = conversationAfterExchange
        totalProposals += calls.count

        let stepResult = StepResult(
            number: stepNumber,
            parts: modelStep.parts,
            toolResults: toolResults,
            finishReason: modelStep.finishReason,
            usage: modelStep.usage
        )
        steps.append(stepResult)
        emitStepSuccess(runtime: runtime, runID: runID, stepNumber: stepNumber, identity: identity, start: stepStart, usage: modelStep.usage, finishReason: modelStep.finishReason)
        try emit(.stepFinished(stepResult))

        let afterBatchSnapshot = RunSnapshot(
            steps: steps,
            pendingToolCalls: [],
            totalToolProposals: totalProposals,
            usage: TokenUsage.sum(steps.map(\.usage))
        )
        let afterBatchReason: FinishReason?
        if totalProposals >= maxToolProposals {
            afterBatchReason = .toolLimit
        } else {
            afterBatchReason = evaluateCustomStop(stopWhen, snapshot: afterBatchSnapshot)
        }
        if let reason = afterBatchReason {
            let value = try output.decode(text: stepText, finishReason: reason)
            let result = GenerationResult(
                runID: runID,
                output: value,
                text: stepText,
                finishReason: reason,
                usage: afterBatchSnapshot.usage,
                steps: steps,
                conversation: conversation,
                pendingToolCalls: []
            )
            try emit(.finish(result))
            return
        }
    }
}

private func evaluatePreDispatchStop(
    stopWhen: StopCondition?,
    stepNumber: Int,
    stepLimit: Int,
    totalProposals: Int,
    batchCount: Int,
    maxToolProposals: Int,
    snapshot: RunSnapshot
) throws -> FinishReason? {
    if stepNumber >= stepLimit {
        return .stepLimit
    }
    if totalProposals + batchCount > maxToolProposals {
        return .toolLimit
    }
    if let reason = evaluateCustomStop(stopWhen, snapshot: snapshot) {
        return reason
    }
    return nil
}

private func executeToolBatch(
    calls: [ToolCall],
    toolMap: [String: Tool],
    runID: UUID,
    stepNumber: Int,
    model: any LanguageModel,
    runtime: AIRuntime,
    controller: RunTimeoutController
) async throws -> [ToolResult] {
    var results: [ToolResult] = []
    for call in calls {
        try controller.checkCancellation(phase: .tool)
        let result = try await executeSingleTool(
            call: call,
            tool: toolMap[call.name],
            runID: runID,
            stepNumber: stepNumber,
            model: model,
            runtime: runtime,
            controller: controller
        )
        results.append(result)
    }
    return results
}

private func executeToolBatchStreaming(
    calls: [ToolCall],
    toolMap: [String: Tool],
    runID: UUID,
    stepNumber: Int,    model: any LanguageModel,
    runtime: AIRuntime,
    controller: RunTimeoutController,
    onResult: (ToolResult) throws -> Void
) async throws -> [ToolResult] {
    var results: [ToolResult] = []
    for call in calls {
        try controller.checkCancellation(phase: .tool)
        let result = try await executeSingleTool(
            call: call,
            tool: toolMap[call.name],
            runID: runID,
            stepNumber: stepNumber,
            model: model,
            runtime: runtime,
            controller: controller
        )
        try onResult(result)
        results.append(result)
    }
    return results
}

private func executeSingleTool(
    call: ToolCall,
    tool: Tool?,
    runID: UUID,
    stepNumber: Int,
    model: any LanguageModel,
    runtime: AIRuntime,
    controller: RunTimeoutController
) async throws -> ToolResult {
    let identity = model.identity
    let start = runtime.timeSource.nowNanoseconds()
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.toolStart,
        runID: runID,
        step: stepNumber,
        providerID: identity.providerID,
        modelID: identity.modelID,
        callID: call.callID,
        toolName: call.name
    ))
    do {
        try controller.checkCancellation(phase: .tool)
        let result: ToolResult
        if let tool {
            result = try await tool.run(
                arguments: call.arguments,
                context: ToolContext(runID: runID, step: stepNumber, callID: call.callID)
            )
        } else {
            result = unknownToolResult(for: call)
        }
        try controller.checkCancellation(phase: .tool)
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.toolFinish,
            runID: runID,
            step: stepNumber,
            providerID: identity.providerID,
            modelID: identity.modelID,
            callID: call.callID,
            toolName: call.name,
            status: result.isError ? .failure : .success,
            duration: elapsedDuration(from: start, to: runtime.timeSource.nowNanoseconds()),
            errorKind: result.failure?.code.rawValue
        ))
        return result
    } catch {
        let mapped = controller.mapCancellationIfNeeded(error)
        let status: TelemetryStatus
        let errorKind: String?
        if let aiError = mapped as? AIError {
            if case .timeout = aiError.kind {
                status = .timeout
            } else {
                status = .failure
            }
            errorKind = aiError.kindLabel
        } else if mapped is CancellationError {
            status = .cancelled
            errorKind = "cancelled"
        } else {
            status = .failure
            errorKind = "unknown"
        }
        emitTelemetry(runtime, TelemetryEvent(
            name: TelemetryEvent.Name.toolFinish,
            runID: runID,
            step: stepNumber,
            providerID: identity.providerID,
            modelID: identity.modelID,
            callID: call.callID,
            toolName: call.name,
            status: status,
            duration: elapsedDuration(from: start, to: runtime.timeSource.nowNanoseconds()),
            errorKind: errorKind
        ))
        throw mapped
    }
}

func emitStepSuccess(
    runtime: AIRuntime,
    runID: UUID,
    stepNumber: Int,
    identity: ModelIdentity,
    start: UInt64,
    usage: TokenUsage,
    finishReason: FinishReason
) {
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.stepFinish,
        runID: runID,
        step: stepNumber,
        providerID: identity.providerID,
        modelID: identity.modelID,
        status: .success,
        duration: elapsedDuration(from: start, to: runtime.timeSource.nowNanoseconds()),
        usage: usage.isEmpty ? nil : usage,
        finishReason: finishReason
    ))
}

func emitStepFailure(
    runtime: AIRuntime,
    runID: UUID,
    stepNumber: Int,
    identity: ModelIdentity,
    start: UInt64,
    error: any Error
) {
    let status: TelemetryStatus
    let errorKind: String?
    if let aiError = error as? AIError {
        if case .timeout = aiError.kind {
            status = .timeout
        } else {
            status = .failure
        }
        errorKind = aiError.kindLabel
    } else if error is CancellationError {
        status = .cancelled
        errorKind = "cancelled"
    } else {
        status = .failure
        errorKind = "unknown"
    }
    emitTelemetry(runtime, TelemetryEvent(
        name: TelemetryEvent.Name.stepFinish,
        runID: runID,
        step: stepNumber,
        providerID: identity.providerID,
        modelID: identity.modelID,
        status: status,
        duration: elapsedDuration(from: start, to: runtime.timeSource.nowNanoseconds()),
        errorKind: errorKind
    ))
}
