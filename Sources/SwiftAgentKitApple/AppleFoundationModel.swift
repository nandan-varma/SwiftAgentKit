#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit

/// Creates Apple Foundation Models model handles for on-device Apple Intelligence generation.
///
/// Handles support text generation, incremental text streaming, guided structured output and
/// native tool calling. Pass tools to `generateText`, `streamText` or `ToolLoopAgent` like
/// any other provider; SwiftAgentKit bridges them to Foundation Models' native `Tool`
/// protocol under the hood and routes every call through the core validation gate before a
/// tool closure executes. Apple Foundation Models requires iOS or iPadOS 26+, macOS 26+ and an
/// available Apple Intelligence model.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
public struct AppleFoundationModelsProvider: Sendable {
    /// Default hard budget for native tool calls within one SDK model invocation.
    public static let defaultMaxToolCalls = 16

    /// Creates a provider.
    public init() {}

    /// Returns a model handle backed by the system on-device language model.
    ///
    /// Availability is checked immediately. When Apple Intelligence is not eligible, not enabled
    /// or the model is not ready, this method throws an actionable AIError describing the reason.
    ///
    /// Supply tools per run through `generateText`, `streamText` or `ToolLoopAgent`.
    /// SwiftAgentKit bridges them to Foundation Models' `Tool` protocol, and each call runs
    /// through the same schema validation and typed decoding as every other provider before
    /// the closure executes. ToolContext.runID identifies that dispatch, step is 1 and callID
    /// is a one-based ordinal within the Apple invocation.
    ///
    /// Apple executes the tool calls inside its `LanguageModelSession`, so a streaming run
    /// emits the model's text events without separate SDK `.toolCall` or `.toolResult`
    /// events. `maxToolCalls` bounds native tool invocations per model call.
    ///
    /// - Parameter maxToolCalls: Hard limit on native tool invocations per model call. Must be positive.
    /// - Returns: A model handle conforming to LanguageModel.
    /// - Throws: AIError with kind configuration or unsupportedCapability when the model or
    ///   configuration is unavailable or invalid.
    public func onDevice(
        maxToolCalls: Int = AppleFoundationModelsProvider.defaultMaxToolCalls
    ) throws -> AppleFoundationModel {
        let identity = AppleFoundationModel.defaultIdentity
        try AppleModelAvailability.requireAvailable(identity: identity)
        let configuration = try Self.prepareConfiguration(
            tools: [],
            maxToolCalls: maxToolCalls,
            identity: identity
        )
        return AppleFoundationModel(identity: identity, maxToolCalls: configuration.maxToolCalls)
    }

    /// Validates tool names, schemas and the native tool-call budget without querying availability.
    static func prepareConfiguration(
        tools: [SwiftAgentKit.Tool],
        maxToolCalls: Int,
        identity: ModelIdentity
    ) throws -> (tools: [PreparedAppleTool], maxToolCalls: Int) {
        guard maxToolCalls >= 1 else {
            throw AIError(
                kind: .configuration,
                message: "maxToolCalls must be at least 1.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "maxToolCalls"
            )
        }
        var names = Set<String>()
        var prepared: [PreparedAppleTool] = []
        for tool in tools {
            guard !tool.name.isEmpty else {
                throw AIError(
                    kind: .configuration,
                    message: "Tool names must not be empty.",
                    providerID: identity.providerID,
                    modelID: identity.modelID
                )
            }
            guard names.insert(tool.name).inserted else {
                throw AIError(
                    kind: .configuration,
                    message: "Duplicate Apple tool name '\(tool.name)'.",
                    providerID: identity.providerID,
                    modelID: identity.modelID
                )
            }
            guard case .object = tool.schema.underlyingSchema else {
                throw AIError(
                    kind: .configuration,
                    message: "Tool '\(tool.name)' input schema must be a closed object.",
                    providerID: identity.providerID,
                    modelID: identity.modelID
                )
            }
            do {
                let parameters = try FoundationModelSchemaLowering.lower(
                    tool.descriptor.schema,
                    name: tool.name,
                    identity: identity
                )
                prepared.append(PreparedAppleTool(tool: tool, parameters: parameters))
            } catch let error as AIError {
                throw AIError(
                    kind: error.kind,
                    message: "Tool '\(tool.name)': \(error.message)",
                    providerID: identity.providerID,
                    modelID: identity.modelID,
                    path: error.path,
                    issues: error.issues
                )
            }
        }
        return (prepared, maxToolCalls)
    }
}

/// A model handle backed by Apple Foundation Models' on-device SystemLanguageModel.
///
/// The handle is stateless and Sendable. Every generate or stream call builds a fresh
/// LanguageModelSession from the portable request history and optional instructions.
/// Tools registered for a run are bridged to Foundation Models' Tool protocol and execute
/// inside Apple's session through the core validation gate. Token usage is unavailable in
/// v2.0 and is reported as empty usage.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
public struct AppleFoundationModel: SwiftAgentKit.NativeToolCallingModel, Sendable {
    /// Provider identifier reported in ModelIdentity.
    public static let providerID = "apple"
    /// Model identifier reported in ModelIdentity.
    public static let modelID = "foundation-models"

    static let defaultIdentity = ModelIdentity(providerID: providerID, modelID: modelID)

    /// Stable provider and model identity.
    public let identity: ModelIdentity

    /// Features supported by this handle.
    ///
    /// Streaming, native schema-constrained structured output and tools are supported. Tools
    /// passed to a run execute natively inside Foundation Models' LanguageModelSession.
    public var capabilities: ModelCapabilities {
        ModelCapabilities(streaming: true, tools: true, structuredOutput: true)
    }

    let maxToolCalls: Int

    init(identity: ModelIdentity, maxToolCalls: Int) {
        self.identity = identity
        self.maxToolCalls = maxToolCalls
    }

    /// Generates one complete response using a fresh LanguageModelSession.
    ///
    /// Direct calls with tool descriptors are rejected because descriptors carry no closures.
    /// Use `generateText`, `streamText` or `ToolLoopAgent` with `tools:` to bridge tools to
    /// Foundation Models' native tool calling.
    ///
    /// - Parameter request: A validated portable model request without tool descriptors.
    /// - Returns: A model step containing text and stop finish reason with empty usage.
    /// - Throws: AIError or CancellationError.
    public func generate(_ request: ModelRequest) async throws -> ModelStep {
        try rejectDirectTools(request)
        return try await generate(request, tools: [])
    }

    /// Generates one complete response with SDK tools bridged to Foundation Models' native tools.
    ///
    /// - Parameters:
    ///   - request: A validated portable model request.
    ///   - tools: Executable tools registered for the run. Each call validates arguments
    ///     against the tool schema before invoking the closure.
    /// - Returns: A model step containing the final text and empty usage.
    /// - Throws: AIError or CancellationError.
    public func generate(_ request: ModelRequest, tools: [SwiftAgentKit.Tool]) async throws -> ModelStep {
        let identity = self.identity
        do {
            try Task.checkCancellation()
            try AppleModelAvailability.requireAvailable(identity: identity)
            guard !(request.output.isStructured && !tools.isEmpty) else {
                throw AIError(
                    kind: .unsupportedCapability,
                    message: "Combining tools with typed structured output is not supported in v2.0.",
                    providerID: identity.providerID,
                    modelID: identity.modelID,
                    path: "tools"
                )
            }
            let configuration = try AppleFoundationModelsProvider.prepareConfiguration(
                tools: tools,
                maxToolCalls: maxToolCalls,
                identity: identity
            )
            let plan = try AppleRequestPlanner.makePlan(request, identity: identity)
            let state = AppleToolInvocationState(limit: maxToolCalls, identity: identity)
            let adapters: [any FoundationModels.Tool] = configuration.tools.map {
                $0.makeAdapter(state: state, identity: identity) as any FoundationModels.Tool
            }
            let session = LanguageModelSession(
                model: .default,
                tools: adapters,
                transcript: plan.transcript
            )
            if let schema = plan.structuredSchema {
                let response = try await session.respond(
                    to: Prompt(plan.promptText),
                    schema: schema,
                    options: plan.options
                )
                guard response.rawContent.isComplete else {
                    throw AIError(
                        kind: .incompleteObject,
                        message: "Apple Foundation Models ended guided generation before the output was complete.",
                        providerID: identity.providerID,
                        modelID: identity.modelID
                    )
                }
                let value = try FoundationModelContent.jsonValue(from: response.rawContent, identity: identity)
                let text = try FoundationModelContent.encode(value, identity: identity)
                try AppleRequestPlan.validate(value, portableSchema: plan.portableSchema, identity: identity)
                return ModelStep(text: text, finishReason: .stop, usage: TokenUsage(), continuation: nil)
            }
            let response = try await session.respond(to: Prompt(plan.promptText), options: plan.options)
            return ModelStep(text: response.content, finishReason: .stop, usage: TokenUsage(), continuation: nil)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw FoundationModelErrorMapper.map(error, identity: identity)
        }
    }

    private func rejectDirectTools(_ request: ModelRequest) throws {
        guard request.tools.isEmpty else {
            let identity = self.identity
            throw AIError(
                kind: .unsupportedCapability,
                message: "Pass tools to generateText, streamText or ToolLoopAgent so SwiftAgentKit can bridge them to Apple Foundation Models' native tool calling.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "tools"
            )
        }
    }

    /// Streams normalized events from a LanguageModelSession.
    ///
    /// Text snapshots that extend the previous rendering are emitted as textDelta events, while
    /// revisions are emitted as textSnapshot replacements. Guided structured output emits
    /// textSnapshot events containing compact JSON for each changed partial snapshot. Every
    /// successful stream ends with exactly one finish event carrying the authoritative step.
    /// Direct calls with tool descriptors fail with unsupportedCapability; use
    /// `streamText` or `ToolLoopAgent` with `tools:` instead.
    ///
    /// - Parameter request: A validated portable model request without tool descriptors.
    /// - Returns: A cold ModelStepStream.
    public func stream(_ request: ModelRequest) -> ModelStepStream {
        if !request.tools.isEmpty {
            let identity = self.identity
            let error = AIError(
                kind: .unsupportedCapability,
                message: "Pass tools to generateText, streamText or ToolLoopAgent so SwiftAgentKit can bridge them to Apple Foundation Models' native tool calling.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "tools"
            )
            return ModelStepStream { continuation in
                continuation.finish(throwing: error)
            }
        }
        return stream(request, tools: [])
    }

    /// Streams normalized events with SDK tools bridged to Foundation Models' native tools.
    ///
    /// Apple executes tool calls inside its session, so the stream emits text deltas or
    /// snapshots and the final finish event without per-tool SDK events.
    ///
    /// - Parameters:
    ///   - request: A validated portable model request.
    ///   - tools: Executable tools registered for the run.
    /// - Returns: A cold ModelStepStream.
    public func stream(_ request: ModelRequest, tools: [SwiftAgentKit.Tool]) -> ModelStepStream {
        let identity = self.identity
        let maxToolCalls = self.maxToolCalls
        return ModelStepStream { continuation in
            let task = Task {
                do {
                    try Task.checkCancellation()
                    try AppleModelAvailability.requireAvailable(identity: identity)
                    guard !(request.output.isStructured && !tools.isEmpty) else {
                        throw AIError(
                            kind: .unsupportedCapability,
                            message: "Combining tools with typed structured output is not supported in v2.0.",
                            providerID: identity.providerID,
                            modelID: identity.modelID,
                            path: "tools"
                        )
                    }
                    let configuration = try AppleFoundationModelsProvider.prepareConfiguration(
                        tools: tools,
                        maxToolCalls: maxToolCalls,
                        identity: identity
                    )
                    let plan = try AppleRequestPlanner.makePlan(request, identity: identity)
                    let state = AppleToolInvocationState(limit: maxToolCalls, identity: identity)
                    let adapters: [any FoundationModels.Tool] = configuration.tools.map {
                        $0.makeAdapter(state: state, identity: identity) as any FoundationModels.Tool
                    }
                    let session = LanguageModelSession(
                        model: .default,
                        tools: adapters,
                        transcript: plan.transcript
                    )
                    if let schema = plan.structuredSchema {
                        let responseStream = session.streamResponse(
                            to: Prompt(plan.promptText),
                            schema: schema,
                            options: plan.options
                        )
                        var iterator = responseStream.makeAsyncIterator()
                        var reducer = StructuredSnapshotReducer()
                        var finalValue: JSONValue?
                        var finalComplete = false
                        var receivedSnapshot = false
                        while true {
                            try Task.checkCancellation()
                            guard let snapshot = try await iterator.next() else {
                                break
                            }
                            receivedSnapshot = true
                            let value = try FoundationModelContent.jsonValue(
                                from: snapshot.rawContent,
                                identity: identity
                            )
                            if let text = try reducer.consume(value, identity: identity) {
                                try emitEvent(.textSnapshot(text), to: continuation)
                            }
                            finalValue = value
                            finalComplete = snapshot.rawContent.isComplete
                        }
                        try Task.checkCancellation()
                        guard receivedSnapshot, let finalValue else {
                            throw AIError(
                                kind: .malformedProtocol,
                                message: "Apple Foundation Models stream ended without a snapshot.",
                                providerID: identity.providerID,
                                modelID: identity.modelID
                            )
                        }
                        guard finalComplete else {
                            throw AIError(
                                kind: .incompleteObject,
                                message: "Apple Foundation Models ended guided generation before the output was complete.",
                                providerID: identity.providerID,
                                modelID: identity.modelID
                            )
                        }
                        try AppleRequestPlan.validate(
                            finalValue,
                            portableSchema: plan.portableSchema,
                            identity: identity
                        )
                        let finalText = try FoundationModelContent.encode(finalValue, identity: identity)
                        try emitEvent(
                            .finish(ModelStep(text: finalText, finishReason: .stop, usage: TokenUsage(), continuation: nil)),
                            to: continuation
                        )
                    } else {
                        let responseStream = session.streamResponse(
                            to: Prompt(plan.promptText),
                            options: plan.options
                        )
                        var iterator = responseStream.makeAsyncIterator()
                        var reducer = TextSnapshotReducer()
                        var finalText: String?
                        var receivedSnapshot = false
                        while true {
                            try Task.checkCancellation()
                            guard let snapshot = try await iterator.next() else {
                                break
                            }
                            receivedSnapshot = true
                            finalText = snapshot.content
                            if let event = reducer.consume(snapshot.content) {
                                try emitEvent(event, to: continuation)
                            }
                        }
                        try Task.checkCancellation()
                        guard receivedSnapshot, let finalText else {
                            throw AIError(
                                kind: .malformedProtocol,
                                message: "Apple Foundation Models stream ended without a snapshot.",
                                providerID: identity.providerID,
                                modelID: identity.modelID
                            )
                        }
                        try emitEvent(
                            .finish(ModelStep(text: finalText, finishReason: .stop, usage: TokenUsage(), continuation: nil)),
                            to: continuation
                        )
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: FoundationModelErrorMapper.map(error, identity: identity))
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

/// Folds cumulative text snapshots into appendable deltas or replacement snapshots.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct TextSnapshotReducer: Sendable {
    private var previous = ""

    /// Consumes one cumulative snapshot and returns the event needed to reach it, if any.
    mutating func consume(_ next: String) -> ModelStreamEvent? {
        if next == previous {
            return nil
        }
        if next.hasPrefix(previous) {
            let delta = String(next.dropFirst(previous.count))
            previous = next
            return .textDelta(delta)
        }
        previous = next
        return .textSnapshot(next)
    }
}

/// Deduplicates structured snapshots and emits the replacement JSON rendering when changed.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct StructuredSnapshotReducer: Sendable {
    private var lastEmitted: JSONValue?

    /// Consumes one replaceable JSON snapshot and returns compact JSON text when it changed.
    mutating func consume(_ value: JSONValue, identity: ModelIdentity) throws -> String? {
        if value == lastEmitted {
            return nil
        }
        lastEmitted = value
        return try FoundationModelContent.encode(value, identity: identity)
    }
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
private func emitEvent(
    _ event: ModelStreamEvent,
    to continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation
) throws {
    switch continuation.yield(event) {
    case .enqueued:
        return
    case .dropped:
        throw AIError(
            kind: .streamCapacity,
            message: "The model stream event buffer overflowed because the consumer was too slow."
        )
    case .terminated:
        throw CancellationError()
    @unknown default:
        throw CancellationError()
    }
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
extension AppleFoundationModelsProvider: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description with no sensitive state.
    public var description: String {
        "AppleFoundationModelsProvider()"
    }

    /// A debug description equal to description.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so dumping never exposes request state.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
extension AppleFoundationModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits request payloads.
    public var description: String {
        "AppleFoundationModel(providerID: \(identity.providerID), modelID: \(identity.modelID), maxToolCalls: \(maxToolCalls))"
    }

    /// A debug description equal to description.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so retrieval and dumping never expose session state.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}
#endif
