import Foundation

/// A model-facing tool description: name, purpose and input schema.
public struct ToolDescriptor: Sendable, Hashable {
    /// Registered tool name.
    public let name: String
    /// Natural-language description of what the tool does.
    public let description: String
    /// Schema for the tool's JSON input object.
    public let schema: Schema

    /// Creates a tool descriptor.
    public init(name: String, description: String, schema: Schema) {
        self.name = name
        self.description = description
        self.schema = schema
    }

    /// The descriptor lowered to a standard JSON Schema document.
    public var jsonSchema: JSONValue {
        schema.jsonSchema
    }
}

/// Stable application-facing failure codes for tool outcomes.
public enum ToolFailureCode: String, Sendable, Hashable, Codable {
    /// The model called a tool name that is not registered.
    case unknownTool
    /// Tool arguments failed local schema validation; the closure never ran.
    case invalidInput
    /// Schema-valid arguments could not be decoded into the typed input.
    case decodingFailed
    /// The tool closure threw an error.
    case executionFailed
    /// The tool's return value could not be JSON-encoded.
    case encodingFailed
    /// The encoded tool result exceeded the size limit.
    case resultTooLarge
}

/// A typed, redacted failure outcome for one tool call.
public struct ToolFailure: Sendable, Hashable, Codable {
    /// Stable application-facing failure code.
    public let code: ToolFailureCode
    /// Minimal model-facing error message. Never contains arbitrary local error descriptions.
    public let message: String
    /// Schema validation issues when the failure was caused by invalid input.
    public let issues: [ValidationIssue]

    /// Creates a tool failure outcome.
    public init(code: ToolFailureCode, message: String, issues: [ValidationIssue] = []) {
        self.code = code
        self.message = message
        self.issues = issues
    }
}

/// The outcome of one accepted tool call.
public enum ToolOutcome: Sendable, Hashable, Codable {
    /// The tool succeeded with an encoded JSON result.
    case success(JSONValue)
    /// The tool failed with a typed, redacted failure.
    case failure(ToolFailure)
}

/// The complete disposition of one tool call.
public struct ToolResult: Sendable, Hashable, Codable {
    /// Tool-call identifier this outcome belongs to.
    public let callID: String
    /// Tool name that was called.
    public let toolName: String
    /// Success payload or typed failure.
    public let outcome: ToolOutcome

    /// Creates a tool result.
    public init(callID: String, toolName: String, outcome: ToolOutcome) {
        self.callID = callID
        self.toolName = toolName
        self.outcome = outcome
    }

    /// Whether the outcome is a failure.
    public var isError: Bool {
        if case .failure = outcome { return true }
        return false
    }

    /// The failure detail when the outcome failed, otherwise `nil`.
    public var failure: ToolFailure? {
        if case .failure(let failure) = outcome { return failure }
        return nil
    }

    /// The minimal string content sent back to the model for this outcome.
    ///
    /// Successful results are encoded as compact JSON; failures use their redacted message.
    public func modelContent() throws -> String {
        switch outcome {
        case .success(let value):
            return try value.encodedString(sortedKeys: true)
        case .failure(let failure):
            return failure.message
        }
    }
}

/// Per-run context passed to a tool closure.
public struct ToolContext: Sendable, Hashable {
    /// Identifier of the SDK run invoking the tool.
    public let runID: UUID
    /// One-based model step that proposed the call.
    public let step: Int
    /// Stable call identifier for the proposal within the run.
    public let callID: String

    /// Creates a tool context.
    public init(runID: UUID, step: Int, callID: String) {
        self.runID = runID
        self.step = step
        self.callID = callID
    }
}

/// A type-erased validated tool registered with a run.
///
/// Create tools with ``tool(_:description:input:schema:execute:)`` so the typed input and
/// output stay visible at the call site. The erasure happens only when the tool value is
/// stored. Every invocation validates raw JSON against the schema before decoding and
/// executing, so invalid inputs never reach the closure.
public struct Tool: Sendable {
    /// Model-facing tool descriptor.
    public let descriptor: ToolDescriptor
    private let invoke: @Sendable (JSONValue, ToolContext) async throws -> ToolResult

    /// Registered tool name.
    public var name: String { descriptor.name }
    /// Tool description.
    public var description: String { descriptor.description }
    /// Input schema.
    public var schema: Schema { descriptor.schema }

    init(
        descriptor: ToolDescriptor,
        invoke: @escaping @Sendable (JSONValue, ToolContext) async throws -> ToolResult
    ) {
        self.descriptor = descriptor
        self.invoke = invoke
    }

    /// Runs schema validation, typed decoding and the tool closure.
    ///
    /// - Returns: A ``ToolResult`` describing success or a typed failure outcome.
    /// - Throws: ``CancellationError`` when the calling task is cancelled, or a configuration
    ///   ``AIError`` if the tool schema itself is invalid.
    func run(arguments: JSONValue, context: ToolContext) async throws -> ToolResult {
        try await invoke(arguments, context)
    }
}

/// Creates a validated tool with a typed `Codable` input and typed `Encodable` output.
///
/// The closure runs only after raw JSON arguments pass ``Schema`` validation and decode into
/// `Input`. Validation issues, decoding failures, closure errors and encoding failures become
/// typed ``ToolOutcome/failure(_:)`` outcomes; cancellation terminates the run instead.
///
/// - Parameters:
///   - name: Unique tool name presented to the model.
///   - description: Natural-language description presented to the model.
///   - input: Typed tool input type.
///   - schema: Closed schema describing the tool's JSON input object.
///   - execute: Application closure invoked with decoded input and run context.
/// - Returns: A type-erased ``Tool`` ready to register with an agent.
public func tool<Input: Decodable & Sendable, Output: Encodable & Sendable>(
    _ name: String,
    description: String,
    input: Input.Type,
    schema: Schema,
    execute: @escaping @Sendable (Input, ToolContext) async throws -> Output
) -> Tool {
    let descriptor = ToolDescriptor(name: name, description: description, schema: schema)
    let invoke: @Sendable (JSONValue, ToolContext) async throws -> ToolResult = { arguments, context in
        let validated = try schema.validate(arguments)
        guard validated.isEmpty else {
            let first = validated.first
            let location = (first?.pointer.isEmpty ?? true) ? "/" : (first?.pointer ?? "/")
            let reason = first?.message ?? "Invalid input."
            let failure = ToolFailure(
                code: .invalidInput,
                message: "Invalid input for tool '\(name)' at \(location): \(reason)",
                issues: validated
            )
            return ToolResult(callID: context.callID, toolName: name, outcome: .failure(failure))
        }

        let decodedInput: Input
        do {
            let data = try arguments.encodedData(sortedKeys: false)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            decodedInput = try decoder.decode(Input.self, from: data)
        } catch {
            let failure = ToolFailure(
                code: .decodingFailed,
                message: "Tool input for '\(name)' did not match the expected format."
            )
            return ToolResult(callID: context.callID, toolName: name, outcome: .failure(failure))
        }

        try Task.checkCancellation()
        let output: Output
        do {
            output = try await execute(decodedInput, context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            let failure = ToolFailure(
                code: .executionFailed,
                message: "Tool '\(name)' failed during execution."
            )
            return ToolResult(callID: context.callID, toolName: name, outcome: .failure(failure))
        }
        if Task.isCancelled {
            throw CancellationError()
        }

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let encoded = try encoder.encode(output)
            guard encoded.count <= JSONParsingLimits.default.maxBytes else {
                let failure = ToolFailure(
                    code: .resultTooLarge,
                    message: "Tool '\(name)' returned a result that exceeds the size limit."
                )
                return ToolResult(callID: context.callID, toolName: name, outcome: .failure(failure))
            }
            let value = try JSONValue(parsing: encoded)
            return ToolResult(callID: context.callID, toolName: name, outcome: .success(value))
        } catch {
            let failure = ToolFailure(
                code: .encodingFailed,
                message: "Tool '\(name)' returned a result that could not be encoded."
            )
            return ToolResult(callID: context.callID, toolName: name, outcome: .failure(failure))
        }
    }
    return Tool(descriptor: descriptor, invoke: invoke)
}