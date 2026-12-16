import Foundation

/// A typed description of the value a run should produce.
///
/// Use ``Output/text``, ``Output/object(_:name:schema:)``, ``Output/array(_:name:elementSchema:)``
/// or ``Output/enumeration(_:name:cases:)`` to construct an output and pass it to
/// ``generateText(model:prompt:messages:conversation:instructions:tools:stopWhen:output:runtime:)``
/// or ``streamText(model:prompt:messages:conversation:instructions:tools:stopWhen:output:runtime:)``.
///
/// This protocol is the common contract for the concrete output types nested under ``Output``.
public protocol OutputSpec: Sendable {
    /// Swift value type produced by a successful run.
    associatedtype Value: Decodable & Sendable

    /// Output shape sent to the provider.
    var intent: OutputIntent { get }

    /// Validates the output configuration before the model is called.
    func validateConfiguration() throws

    /// Produces the typed output from the authoritative final text.
    func decode(text: String, finishReason: FinishReason) throws -> Value
}

/// Default output validation behavior.
public extension OutputSpec {
    /// Validates the schema for structured intents and does nothing for text output.
    func validateConfiguration() throws {
        if case .structured(_, let schema) = intent {
            try schema.validateSchema()
        }
    }
}

/// Namespace for typed run outputs.
///
/// Concrete outputs are ``Output/Text``, ``Output/Object``, ``Output/Array`` and
/// ``Output/Enumeration``.
public enum Output {
    /// Plain text output whose ``Value`` is `String`.
    public struct Text: OutputSpec {
        /// The value type produced by text output.
        public typealias Value = String

        /// Creates a text output description.
        public init() {}

        /// The text output intent.
        public var intent: OutputIntent { .text }

        /// Returns the model's authoritative final text.
        public func decode(text: String, finishReason: FinishReason) throws -> String {
            text
        }
    }

    /// Native schema-constrained object output decoded into a `Decodable` type.
    public struct Object<Value: Decodable & Sendable>: OutputSpec {
        /// Optional structured-output name sent to the provider.
        public let name: String?
        /// Schema describing the JSON object.
        public let schema: Schema

        /// Creates an object output description.
        public init(name: String? = nil, schema: Schema) {
            self.name = name
            self.schema = schema
        }

        /// The structured output intent.
        public var intent: OutputIntent {
            .structured(name: name, schema: schema)
        }

        /// Validates that the schema is a closed object schema and is internally consistent.
        public func validateConfiguration() throws {
            try schema.validateSchema()
            guard case .object = schema.underlyingSchema else {
                throw AIError(kind: .configuration, message: "Output.object requires a root .object schema.", path: "/")
            }
        }

        /// Parses, validates and decodes the final output.
        public func decode(text: String, finishReason: FinishReason) throws -> Value {
            try decodeStructuredOutput(Value.self, text: text, finishReason: finishReason, schema: schema)
        }
    }

    /// Native schema-constrained array output decoded into an array of elements.
    public struct Array<Element: Decodable & Sendable>: OutputSpec {
        /// The value type produced by array output.
        public typealias Value = [Element]
        /// Optional structured-output name sent to the provider.
        public let name: String?
        /// Schema describing each element.
        public let elementSchema: Schema

        /// Creates an array output description from an element schema.
        public init(name: String? = nil, elementSchema: Schema) {
            self.name = name
            self.elementSchema = elementSchema
        }

        /// The schema describing the complete JSON array.
        public var schema: Schema {
            .array(of: elementSchema)
        }

        /// The structured output intent.
        public var intent: OutputIntent {
            .structured(name: name, schema: schema)
        }

        /// Validates the array schema and element schema.
        public func validateConfiguration() throws {
            try schema.validateSchema()
        }

        /// Parses, validates and decodes the final output.
        public func decode(text: String, finishReason: FinishReason) throws -> [Element] {
            try decodeStructuredOutput([Element].self, text: text, finishReason: finishReason, schema: schema)
        }
    }

    /// Native schema-constrained string-enum output decoded into a `Decodable` type.
    public struct Enumeration<Value: Decodable & Sendable>: OutputSpec {
        /// Optional structured-output name sent to the provider.
        public let name: String?
        /// Allowed string cases.
        public let cases: [String]

        /// Creates an enumeration output description.
        public init(name: String? = nil, cases: [String]) {
            self.name = name
            self.cases = cases
        }

        /// The schema describing the allowed strings.
        public var schema: Schema {
            .string(allowed: cases)
        }

        /// The structured output intent.
        public var intent: OutputIntent {
            .structured(name: name, schema: schema)
        }

        /// Validates the case list.
        public func validateConfiguration() throws {
            try schema.validateSchema()
        }

        /// Parses, validates and decodes the final output.
        public func decode(text: String, finishReason: FinishReason) throws -> Value {
            try decodeStructuredOutput(Value.self, text: text, finishReason: finishReason, schema: schema)
        }
    }

    /// The plain text output.
    public static var text: Text {
        Text()
    }

    /// Creates a structured object output.
    ///
    /// - Parameters:
    ///   - type: The `Decodable` value type to produce.
    ///   - name: Optional schema name sent to providers that require one.
    ///   - schema: Closed object schema describing the value.
    public static func object<T: Decodable & Sendable>(
        _ type: T.Type,
        name: String? = nil,
        schema: Schema
    ) -> Object<T> {
        Object<T>(name: name, schema: schema)
    }

    /// Creates a structured array output.
    ///
    /// - Parameters:
    ///   - type: The element type to decode.
    ///   - name: Optional schema name sent to providers that require one.
    ///   - elementSchema: Schema describing each array element.
    public static func array<T: Decodable & Sendable>(
        _ type: T.Type,
        name: String? = nil,
        elementSchema: Schema
    ) -> Array<T> {
        Array<T>(name: name, elementSchema: elementSchema)
    }

    /// Creates a structured string-enumeration output.
    ///
    /// - Parameters:
    ///   - type: The `Decodable` type that decodes from a JSON string (for example a
    ///     `String`-backed `RawRepresentable` enum).
    ///   - name: Optional schema name sent to providers that require one.
    ///   - cases: Allowed string values.
    public static func enumeration<T: Decodable & Sendable>(
        _ type: T.Type,
        name: String? = nil,
        cases: [String]
    ) -> Enumeration<T> {
        Enumeration<T>(name: name, cases: cases)
    }
}

/// The result of one step in a run, including any tool outcomes produced for that step.
public struct StepResult: Sendable, Hashable {
    /// One-based step number.
    public let number: Int
    /// Ordered text and tool-call parts reported by the model.
    public let parts: [ModelStepPart]
    /// Model text for this step.
    public let text: String
    /// Complete tool-call proposals in this step, including pending proposals.
    public let toolCalls: [ToolCall]
    /// Accepted tool outcomes for this step, in model order. Pending proposals have no result.
    public let toolResults: [ToolResult]
    /// The model step's finish reason.
    public let finishReason: FinishReason
    /// The model step's token usage.
    public let usage: TokenUsage

    /// Creates a step result from parts and tool outcomes.
    public init(
        number: Int,
        parts: [ModelStepPart],
        toolResults: [ToolResult],
        finishReason: FinishReason,
        usage: TokenUsage
    ) {
        self.number = number
        self.parts = parts
        var text = ""
        var calls: [ToolCall] = []
        for part in parts {
            switch part {
            case .text(let value):
                text += value
            case .toolCall(let call):
                calls.append(call)
            }
        }
        self.text = text
        self.toolCalls = calls
        self.toolResults = toolResults
        self.finishReason = finishReason
        self.usage = usage
    }
}

/// The complete outcome of a successful generation run.
public struct GenerationResult<Value: Sendable>: Sendable {
    /// Identifier shared by telemetry events and tool contexts for this run.
    public let runID: UUID
    /// The typed final output.
    public let output: Value
    /// The authoritative text of the final step.
    public let text: String
    /// Why the run ended.
    public let finishReason: FinishReason
    /// Aggregated token usage across steps.
    public let usage: TokenUsage
    /// Every step in order; earlier step text is retained here.
    public let steps: [StepResult]
    /// Portable conversation including only complete, provider-legal exchanges.
    public let conversation: Conversation
    /// Tool-call proposals that were not executed because a budget or stop condition ended the run.
    public let pendingToolCalls: [ToolCall]

    /// Creates a generation result.
    public init(
        runID: UUID = UUID(),
        output: Value,
        text: String,
        finishReason: FinishReason,
        usage: TokenUsage,
        steps: [StepResult],
        conversation: Conversation,
        pendingToolCalls: [ToolCall] = []
    ) {
        self.runID = runID
        self.output = output
        self.text = text
        self.finishReason = finishReason
        self.usage = usage
        self.steps = steps
        self.conversation = conversation
        self.pendingToolCalls = pendingToolCalls
    }
}

/// Ordered events emitted by ``streamText(model:prompt:messages:conversation:instructions:tools:stopWhen:output:runtime:)``.
public enum StreamEvent<Value: Sendable>: Sendable {
    /// A new model step started. Text events after this belong to the new step.
    case stepStarted(Int)
    /// An appendable text fragment.
    case textDelta(String)
    /// A replacement of the whole current-step text rendering.
    case textSnapshot(String)
    /// The provider started publishing tool-call argument fragments.
    case toolInputStarted(ToolInputStarted)
    /// The provider published one tool-call argument fragment.
    case toolInputDelta(ToolInputDelta)
    /// A complete, validated tool-call proposal. Argument fragments never execute tools.
    case toolCall(ToolCall)
    /// The disposition of one accepted tool call.
    case toolResult(ToolResult)
    /// A step completed with its usage, finish reason and tool outcomes.
    case stepFinished(StepResult)
    /// A replaceable partial structured-output snapshot of complete values seen so far.
    case partial(JSONValue)
    /// The single successful terminal event of the stream.
    case finish(GenerationResult<Value>)
}

private func decodeStructuredOutput<T: Decodable>(
    _ type: T.Type,
    text: String,
    finishReason: FinishReason,
    schema: Schema
) throws -> T {
    switch finishReason {
    case .refusal:
        throw AIError(kind: .refusal, message: "The model refused to produce structured output.")
    case .contentFilter:
        throw AIError(kind: .refusal, message: "Structured output was blocked by a content filter.")
    case .length:
        throw AIError(kind: .incompleteObject, message: "Structured output ended before the object was complete.")
    case .toolCalls:
        throw AIError(kind: .malformedProtocol, message: "Model returned tool-call output for a structured-output request.")
    default:
        break
    }

    let data = Data(text.utf8)
    let json: JSONValue
    do {
        json = try JSONValue(parsing: data)
    } catch let error as AIError {
        throw error
    }
    let issues = try schema.validate(json)
    guard issues.isEmpty else {
        let first = issues.first
        throw AIError(
            kind: .schema,
            message: "Structured output does not satisfy the schema.",
            path: first?.pointer,
            issues: issues
        )
    }
    do {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: data)
    } catch let error as DecodingError {
        throw mapDecodingError(error, type: T.self)
    } catch {
        throw AIError(kind: .decoding, message: "Structured output could not be decoded as \(T.self).")
    }
}

private func mapDecodingError(_ error: DecodingError, type: Any.Type) -> AIError {
    switch error {
    case .keyNotFound(let key, let context):
        let pointer = codingPointer(context.codingPath + [key])
        return AIError(
            kind: .decoding,
            message: "Required key '\(key.stringValue)' is missing.",
            path: pointer
        )
    case .valueNotFound(_, let context):
        let pointer = codingPointer(context.codingPath)
        return AIError(
            kind: .decoding,
            message: "Value is null or missing at \(pointer.isEmpty ? "/" : pointer).",
            path: pointer
        )
    case .typeMismatch(_, let context):
        let pointer = codingPointer(context.codingPath)
        return AIError(
            kind: .decoding,
            message: "Value at \(pointer.isEmpty ? "/" : pointer) has an unexpected type.",
            path: pointer
        )
    case .dataCorrupted(let context):
        let pointer = codingPointer(context.codingPath)
        return AIError(
            kind: .decoding,
            message: "Value at \(pointer.isEmpty ? "/" : pointer) could not be decoded.",
            path: pointer
        )
    @unknown default:
        return AIError(kind: .decoding, message: "Structured output could not be decoded as \(type).")
    }
}

private func codingPointer(_ codingPath: [any CodingKey]) -> String {
    var pointer = ""
    for key in codingPath {
        if let index = key.intValue {
            pointer += "/\(index)"
        } else {
            pointer += "/" + Schema.escapePointerToken(key.stringValue)
        }
    }
    return pointer
}