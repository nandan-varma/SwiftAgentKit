#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit

/// A SwiftAgentKit tool paired with its lowered native guided-generation schema.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct PreparedAppleTool: Sendable {
    let tool: SwiftAgentKit.Tool
    let parameters: GenerationSchema

    func makeAdapter(state: AppleToolInvocationState, identity: ModelIdentity) -> AppleToolAdapter {
        AppleToolAdapter(
            name: tool.name,
            description: tool.description,
            parameters: parameters,
            tool: tool,
            state: state,
            identity: identity
        )
    }
}

/// Per-invocation tool call budget and call identity shared by adapters in one Apple session.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
actor AppleToolInvocationState {
    nonisolated let limit: Int
    nonisolated let identity: ModelIdentity
    private var calls = 0

    init(limit: Int, identity: ModelIdentity) {
        self.limit = limit
        self.identity = identity
    }

    /// Reserves one tool call within the hard budget and returns its one-based ordinal.
    func beginCall() throws -> Int {
        guard calls < limit else {
            throw AIError(
                kind: .configuration,
                message: "Apple Foundation Models exceeded the native tool-call budget of \(limit) calls. Raise maxToolCalls or simplify the task.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
        calls += 1
        return calls
    }
}

/// Arguments wrapper that lets a bridged tool accept Apple generated content.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct AppleGeneratedArguments: ConvertibleFromGeneratedContent, Sendable {
    let content: GeneratedContent

    init(_ content: GeneratedContent) throws {
        self.content = content
    }
}

/// Adapter that exposes a SwiftAgentKit Tool through FoundationModels' Tool protocol.
///
/// Each invocation delegates execution to the SwiftAgentKit runner through a single-step
/// ToolLoopAgent, so schema validation, typed decoding, closure execution and result encoding
/// use the same core contract as every other provider.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct AppleToolAdapter: FoundationModels.Tool {
    let name: String
    let description: String
    let parameters: GenerationSchema
    let tool: SwiftAgentKit.Tool
    let state: AppleToolInvocationState
    let identity: ModelIdentity

    func call(arguments: AppleGeneratedArguments) async throws -> String {
        try Task.checkCancellation()
        let ordinal = try await state.beginCall()
        let argumentsValue = try FoundationModelContent.jsonValue(
            from: arguments.content,
            identity: identity
        )
        let result: ToolResult
        do {
            result = try await AppleToolRunner.run(
                tool: tool,
                arguments: argumentsValue,
                callID: "apple-\(ordinal)",
                identity: identity
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AIError {
            throw error.withContext(identity)
        }
        if Task.isCancelled {
            throw CancellationError()
        }
        switch result.outcome {
        case .success(let value):
            return try encodedModelContent(value)
        case .failure(let failure):
            return failure.message
        }
    }

    private func encodedModelContent(_ value: JSONValue) throws -> String {
        let encoded: Data
        do {
            encoded = try value.encodedData(sortedKeys: true)
        } catch {
            return "Tool '\(name)' returned a result that could not be encoded."
        }
        guard encoded.count <= JSONParsingLimits.default.maxBytes else {
            return "Tool '\(name)' returned a result that exceeds the size limit."
        }
        guard let text = String(data: encoded, encoding: .utf8) else {
            return "Tool '\(name)' returned a result that could not be encoded."
        }
        return text
    }
}

/// Executes one core Tool for one model-proposed tool call through the public runner.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum AppleToolRunner {
    static func run(
        tool: SwiftAgentKit.Tool,
        arguments: JSONValue,
        callID: String,
        identity: ModelIdentity
    ) async throws -> ToolResult {
        let call = ToolCall(callID: callID, name: tool.name, arguments: arguments)
        let model = SingleToolCallModel(call: call)
        let agent: ToolLoopAgent
        do {
            agent = try ToolLoopAgent(
                model: model,
                tools: [tool],
                stopWhen: .custom { snapshot in
                    snapshot.steps.contains { !$0.toolResults.isEmpty }
                }
            )
        } catch let error as AIError {
            throw error.withContext(identity)
        }
        let result: GenerationResult<String>
        do {
            result = try await agent.generate(conversation: Conversation(messages: [.user("")]))
        } catch let error as AIError {
            throw error.withContext(identity)
        }
        guard let toolResult = result.steps.first?.toolResults.first else {
            throw AIError(
                kind: .malformedProtocol,
                message: "Bridged Apple tool execution did not produce a tool result.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
        return toolResult
    }
}

/// One-step scripted model that proposes a single tool call to the core runner.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
private struct SingleToolCallModel: SwiftAgentKit.LanguageModel, Sendable {
    let identity = ModelIdentity(providerID: "apple-tool-bridge", modelID: "single-tool-step")
    var capabilities: ModelCapabilities {
        ModelCapabilities(streaming: true, tools: true, structuredOutput: false)
    }
    let call: ToolCall

    func generate(_ request: ModelRequest) async throws -> ModelStep {
        ModelStep(parts: [.toolCall(call)], finishReason: .toolCalls)
    }

    func stream(_ request: ModelRequest) -> ModelStepStream {
        let step = ModelStep(parts: [.toolCall(call)], finishReason: .toolCalls)
        return ModelStepStream { continuation in
            _ = continuation.yield(.finish(step))
            continuation.finish()
        }
    }
}
#endif
