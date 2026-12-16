import Foundation

/// Stable provider and model identity for a model handle.
public struct ModelIdentity: Sendable, Hashable, Codable {
    /// Identifier of the provider, for example `openai` or `anthropic`.
    public let providerID: String
    /// Identifier of the model within the provider.
    public let modelID: String

    /// Creates a model identity.
    public init(providerID: String, modelID: String) {
        self.providerID = providerID
        self.modelID = modelID
    }
}

/// Features a model handle supports. The runner checks these before any transport call.
public struct ModelCapabilities: Sendable, Hashable, Codable {
    /// Whether the model supports streaming responses.
    public var streaming: Bool
    /// Whether the model supports tool descriptors and tool-call responses.
    public var tools: Bool
    /// Whether the model supports native schema-constrained structured output.
    public var structuredOutput: Bool

    /// Creates a capability set. Defaults describe a streaming text-only model.
    public init(streaming: Bool = true, tools: Bool = false, structuredOutput: Bool = false) {
        self.streaming = streaming
        self.tools = tools
        self.structuredOutput = structuredOutput
    }
}

/// The output shape requested from a model.
public enum OutputIntent: Sendable, Hashable {
    /// Plain text output.
    case text
    /// A JSON value constrained by a native structured-output schema.
    case structured(name: String?, schema: Schema)

    /// The structured-output schema, or `nil` for text output.
    public var schema: Schema? {
        if case .structured(_, let schema) = self { return schema }
        return nil
    }

    /// Whether the request asks for structured output.
    public var isStructured: Bool {
        if case .structured = self { return true }
        return false
    }
}

/// A validated, portable model request produced by the runner for one model step.
public struct ModelRequest: Sendable, Hashable {
    /// Portable messages to send to the model.
    public var messages: [ModelMessage]
    /// Optional system or developer instructions, separate from user content.
    public var instructions: String?
    /// Same-provider continuation scoped to this model, when continuing a conversation.
    public var continuation: ModelContinuation?
    /// Optional sampling temperature.
    public var temperature: Double?
    /// Optional nucleus sampling probability.
    public var topP: Double?
    /// Optional maximum output token count.
    public var maxOutputTokens: Int?
    /// Optional stop sequences.
    public var stopSequences: [String]
    /// Requested output shape.
    public var output: OutputIntent
    /// Tool descriptors only; tools never expose their executable closures to providers.
    public var tools: [ToolDescriptor]
    /// Optional idle timeout for byte streams, supplied by the runtime.
    public var idleTimeout: Duration?

    /// Creates a model request.
    public init(
        messages: [ModelMessage] = [],
        instructions: String? = nil,
        continuation: ModelContinuation? = nil,
        temperature: Double? = nil,
        topP: Double? = nil,
        maxOutputTokens: Int? = nil,
        stopSequences: [String] = [],
        output: OutputIntent = .text,
        tools: [ToolDescriptor] = [],
        idleTimeout: Duration? = nil
    ) {
        self.messages = messages
        self.instructions = instructions
        self.continuation = continuation
        self.temperature = temperature
        self.topP = topP
        self.maxOutputTokens = maxOutputTokens
        self.stopSequences = stopSequences
        self.output = output
        self.tools = tools
        self.idleTimeout = idleTimeout
    }
}

/// Why a model step or run ended.
public enum FinishReason: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The model or run reached a natural stop.
    case stop
    /// The model reached its output token limit.
    case length
    /// The model step finished by proposing tool calls.
    case toolCalls
    /// The provider stopped because of a content filter.
    case contentFilter
    /// The model refused the request.
    case refusal
    /// The run stopped at its model-step budget.
    case stepLimit
    /// The run stopped at its tool-proposal budget.
    case toolLimit
    /// A caller-supplied stop condition ended the run.
    case stopCondition
    /// A provider-specific reason the SDK does not recognize; the raw reason is preserved.
    case unknown(String)

    /// A human-readable label for the finish reason.
    public var description: String {
        switch self {
        case .stop: return "stop"
        case .length: return "length"
        case .toolCalls: return "toolCalls"
        case .contentFilter: return "contentFilter"
        case .refusal: return "refusal"
        case .stepLimit: return "stepLimit"
        case .toolLimit: return "toolLimit"
        case .stopCondition: return "stopCondition"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }
}

/// Token accounting for one model attempt, step or run.
///
/// Every field is optional and distinct. Summing across steps only fills a field when every
/// step reported that field; missing values are never replaced with zero.
public struct TokenUsage: Sendable, Hashable, Codable {
    /// Input tokens reported by the provider.
    public var inputTokens: Int?
    /// Output tokens reported by the provider.
    public var outputTokens: Int?
    /// Total tokens reported by the provider.
    public var totalTokens: Int?
    /// Cached input tokens reported by the provider.
    public var cachedInputTokens: Int?
    /// Reasoning output tokens reported by the provider.
    public var reasoningTokens: Int?

    /// Creates token usage with any subset of fields reported.
    public init(
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        totalTokens: Int? = nil,
        cachedInputTokens: Int? = nil,
        reasoningTokens: Int? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.totalTokens = totalTokens
        self.cachedInputTokens = cachedInputTokens
        self.reasoningTokens = reasoningTokens
    }

    /// Usage with no reported fields.
    public static let none = TokenUsage()

    /// Whether no field was reported.
    public var isEmpty: Bool {
        inputTokens == nil && outputTokens == nil && totalTokens == nil && cachedInputTokens == nil && reasoningTokens == nil
    }

    /// Sums each field across usages only when every usage reported that field.
    ///
    /// - Parameter usages: Step usages in order. An empty array yields ``none``.
    /// - Returns: Aggregated usage with nil fields where any step omitted them.
    public static func sum(_ usages: [TokenUsage]) -> TokenUsage {
        guard !usages.isEmpty else { return .none }
        func total(_ keyPath: KeyPath<TokenUsage, Int?>) -> Int? {
            var sum = 0
            for usage in usages {
                guard let value = usage[keyPath: keyPath] else { return nil }
                let (added, overflow) = sum.addingReportingOverflow(value)
                guard !overflow else { return nil }
                sum = added
            }
            return sum
        }
        return TokenUsage(
            inputTokens: total(\.inputTokens),
            outputTokens: total(\.outputTokens),
            totalTokens: total(\.totalTokens),
            cachedInputTokens: total(\.cachedInputTokens),
            reasoningTokens: total(\.reasoningTokens)
        )
    }
}

/// One ordered part of a complete model step.
public enum ModelStepPart: Sendable, Hashable, Codable {
    /// Text produced in this step.
    case text(String)
    /// A complete tool-call proposal produced in this step.
    case toolCall(ToolCall)
}

/// The authoritative complete result of one model invocation.
public struct ModelStep: Sendable, Hashable, Codable {
    /// Ordered text and tool-call parts.
    public var parts: [ModelStepPart]
    /// Provider-reported finish reason for this step.
    public var finishReason: FinishReason
    /// Provider-reported token usage for this step.
    public var usage: TokenUsage
    /// Opaque continuation material to carry into the next same-model step.
    public var continuation: ModelContinuation?

    /// Creates a model step from ordered parts.
    public init(
        parts: [ModelStepPart] = [],
        finishReason: FinishReason = .stop,
        usage: TokenUsage = TokenUsage(),
        continuation: ModelContinuation? = nil
    ) {
        self.parts = parts
        self.finishReason = finishReason
        self.usage = usage
        self.continuation = continuation
    }

    /// Creates a text-only model step.
    public init(
        text: String,
        finishReason: FinishReason = .stop,
        usage: TokenUsage = TokenUsage(),
        continuation: ModelContinuation? = nil
    ) {
        self.init(parts: [.text(text)], finishReason: finishReason, usage: usage, continuation: continuation)
    }

    /// All text parts concatenated in order.
    public var text: String {
        var result = ""
        for part in parts {
            if case .text(let value) = part {
                result += value
            }
        }
        return result
    }

    /// Complete tool-call proposals in order.
    public var toolCalls: [ToolCall] {
        parts.compactMap { part in
            if case .toolCall(let call) = part { return call }
            return nil
        }
    }
}

/// A normalized event emitted by a provider's raw model stream.
public enum ModelStreamEvent: Sendable, Hashable {
    /// An appendable text fragment.
    case textDelta(String)
    /// A replacement of the whole current text rendering.
    case textSnapshot(String)
    /// The provider started streaming tool-call arguments for a call.
    case toolInputStarted(ToolInputStarted)
    /// The provider streamed a fragment of tool-call argument JSON.
    case toolInputDelta(ToolInputDelta)
    /// The terminal, authoritative step. Must be the final event of a successful stream.
    case finish(ModelStep)
}

/// A provider's normalized single-model-invocation event sequence.
///
/// A successful stream ends with exactly one ``ModelStreamEvent/finish(_:)``. Providers must
/// stream real incremental events rather than emitting non-streamed output in a single chunk.
public struct ModelStepStream: AsyncSequence, Sendable {
    /// Element type of the stream.
    public typealias Element = ModelStreamEvent
    private let stream: AsyncThrowingStream<ModelStreamEvent, Error>

    /// Wraps an asynchronous stream of normalized provider events.
    public init(_ stream: AsyncThrowingStream<ModelStreamEvent, Error>) {
        self.stream = stream
    }

    /// Creates a normalized stream from a continuation-building closure.
    public init(_ build: @escaping @Sendable (AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) -> Void) {
        self.stream = AsyncThrowingStream(bufferingPolicy: .unbounded, build)
    }

    /// Creates an async iterator over the provider events.
    public func makeAsyncIterator() -> AsyncThrowingStream<ModelStreamEvent, Error>.AsyncIterator {
        stream.makeAsyncIterator()
    }
}

/// A chat or language model handle with portable request and normalized step contracts.
public protocol LanguageModel: Sendable {
    /// Stable provider and model identity.
    var identity: ModelIdentity { get }
    /// Features the handle supports.
    var capabilities: ModelCapabilities { get }
    /// Generates one complete model step.
    func generate(_ request: ModelRequest) async throws -> ModelStep
    /// Streams one model step as normalized incremental events and a terminal step.
    func stream(_ request: ModelRequest) -> ModelStepStream
}

/// A language model that executes SDK tools natively inside one model invocation.
///
/// When a run registers tools and the model conforms to this protocol, the runner passes the
/// executable ``Tool`` values alongside the validated ``ModelRequest`` instead of driving a
/// Swift-side tool loop. Implementations bridge the tools to the provider's native tool API and
/// must route every invocation through the core validation gate so invalid inputs never reach
/// a tool closure. The provider's native budget bounds tool calls within one invocation.
public protocol NativeToolCallingModel: LanguageModel {
    /// Generates one final step with tools executed inside the provider's native session.
    func generate(_ request: ModelRequest, tools: [Tool]) async throws -> ModelStep
    /// Streams one final step with tools executed inside the provider's native session.
    func stream(_ request: ModelRequest, tools: [Tool]) -> ModelStepStream
    /// Whether the runner may retry a failed native tool invocation because the adapter
    /// proves no tool closure executed before the failure.
    ///
    /// Native adapters execute tools inside the model invocation, so retrying by default could
    /// duplicate side effects. Adapters must opt in explicitly when they can prove no tool ran.
    func canRetryNativeInvocation(after error: AIError) -> Bool
}

public extension NativeToolCallingModel {
    /// Native tool invocations are not retried unless an adapter explicitly proves no tool ran.
    func canRetryNativeInvocation(after error: AIError) -> Bool {
        false
    }
}

/// A batch of embedding vectors in input order.
public struct EmbeddingBatch: Sendable, Hashable {
    /// Embedding vectors, one per input value, in input order.
    public let embeddings: [[Float]]
    /// Token usage reported by the provider, when available.
    public let usage: TokenUsage?
    /// Model identifier reported for the batch, when available.
    public let modelID: String?

    /// Creates an embedding batch.
    public init(embeddings: [[Float]], usage: TokenUsage? = nil, modelID: String? = nil) {
        self.embeddings = embeddings
        self.usage = usage
        self.modelID = modelID
    }
}

/// A single embedding vector.
public struct EmbeddingResult: Sendable, Hashable {
    /// The embedding vector.
    public let embedding: [Float]
    /// Token usage reported by the provider, when available.
    public let usage: TokenUsage?
    /// Model identifier reported for the embedding, when available.
    public let modelID: String?

    /// Creates a single embedding result.
    public init(embedding: [Float], usage: TokenUsage? = nil, modelID: String? = nil) {
        self.embedding = embedding
        self.usage = usage
        self.modelID = modelID
    }
}

/// A model handle that converts text values into embedding vectors.
public protocol EmbeddingModel: Sendable {
    /// Stable provider and model identity.
    var identity: ModelIdentity { get }
    /// Maximum number of values the handle accepts in one call to ``embed(_:)``.
    var batchLimit: Int { get }
    /// Embeds values in order and returns one vector per value.
    func embed(_ values: [String]) async throws -> EmbeddingBatch
}