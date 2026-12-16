import Foundation

/// A read-only snapshot of an in-progress run passed to custom stop predicates.
public struct RunSnapshot: Sendable {
    /// Completed steps so far, or completed steps plus the newly received step before dispatch.
    public let steps: [StepResult]
    /// Tool-call proposals in the newly received step when evaluated before dispatch.
    public let pendingToolCalls: [ToolCall]
    /// Total number of tool proposals seen in the run, including rejected inputs and pending proposals.
    public let totalToolProposals: Int
    /// Aggregated usage across ``steps``.
    public let usage: TokenUsage

    /// Creates a read-only run snapshot.
    public init(steps: [StepResult], pendingToolCalls: [ToolCall], totalToolProposals: Int, usage: TokenUsage) {
        self.steps = steps
        self.pendingToolCalls = pendingToolCalls
        self.totalToolProposals = totalToolProposals
        self.usage = usage
    }

    /// Number of model steps received so far.
    public var stepCount: Int {
        steps.count
    }

    /// Text of the most recently received step.
    public var text: String {
        steps.last?.text ?? ""
    }

    /// Accepted tool outcomes across all steps in the snapshot.
    public var toolResults: [ToolResult] {
        steps.flatMap(\.toolResults)
    }

    /// Finish reason reported by the most recently received step.
    public var finishReason: FinishReason {
        steps.last?.finishReason ?? .stop
    }
}

/// A user stop condition evaluated against a read-only ``RunSnapshot``.
///
/// The SDK always enforces a finite default budget of eight model steps and 16 tool proposals.
/// A ``stepCount(_:)`` condition tightens the step limit; values outside `1...8` are rejected.
public enum StopCondition: Sendable {
    /// Stop before another request once the given number of steps has been received (1...8).
    case stepCount(Int)
    /// Stop when any child condition matches.
    case any([StopCondition])
    /// Stop when a pure, sendable predicate returns `true` for the snapshot.
    case custom(@Sendable (RunSnapshot) -> Bool)
}

/// A bounded, application-defined tool-calling agent over one model handle.
///
/// The agent runs model steps sequentially, validates every tool input against its schema
/// before invoking the tool closure, executes tool batches in model order, and stops at the
/// default hard budget of eight model steps and 16 tool proposals unless tightened by
/// ``stopWhen``.
public struct ToolLoopAgent: Sendable {
    private let model: any LanguageModel
    private let tools: [Tool]
    private let instructions: String?
    private let stopWhen: StopCondition?
    private let runtime: AIRuntime

    /// Creates a bounded tool-loop agent.
    ///
    /// - Parameters:
    ///   - model: Model handle to invoke.
    ///   - tools: Tools with unique names and valid schemas.
    ///   - instructions: Optional system or developer instructions.
    ///   - stopWhen: Optional user stop conditions tightening the default budget.
    ///   - runtime: Retry, timeout, middleware and telemetry configuration.
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` for duplicate tool names,
    ///   invalid tool schemas, an invalid stop condition or invalid runtime settings.
    public init(
        model: any LanguageModel,
        tools: [Tool] = [],
        instructions: String? = nil,
        stopWhen: StopCondition? = nil,
        runtime: AIRuntime = AIRuntime()
    ) throws {
        try validateTools(tools)
        try validateStopCondition(stopWhen)
        try runtime.validate()
        self.model = model
        self.tools = tools
        self.instructions = instructions
        self.stopWhen = stopWhen
        self.runtime = runtime
    }

    /// Generates a final text reply for a single prompt.
    public func generate(prompt: String) async throws -> GenerationResult<String> {
        try await generateText(
            model: model,
            prompt: prompt,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Generates a final text reply for portable message history.
    public func generate(messages: [ModelMessage]) async throws -> GenerationResult<String> {
        try await generateText(
            model: model,
            messages: messages,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Generates a final text reply continuing a portable conversation.
    public func generate(conversation: Conversation) async throws -> GenerationResult<String> {
        try await generateText(
            model: model,
            conversation: conversation,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Streams normalized events for a single prompt.
    public func stream(prompt: String) -> TextStream {
        streamText(
            model: model,
            prompt: prompt,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Streams normalized events for portable message history.
    public func stream(messages: [ModelMessage]) -> TextStream {
        streamText(
            model: model,
            messages: messages,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Streams normalized events continuing a portable conversation.
    public func stream(conversation: Conversation) -> TextStream {
        streamText(
            model: model,
            conversation: conversation,
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }
}