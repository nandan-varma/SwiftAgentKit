import Foundation
import SwiftAgentKit

/// A language model handle backed by an OpenAI-compatible Chat Completions endpoint.
///
/// The same mapper serves ``OpenAIProvider/chat(_:options:)`` and
/// ``OpenAICompatibleProvider/chat(_:options:)``. It maps choice 0, text and tool-call deltas
/// by index, finish reasons and the `[DONE]` marker, and accepts the optional final usage-only
/// chunk. Capabilities such as tools, structured output and streamed usage are checked before
/// any transport call.
public struct OpenAIChatModel: LanguageModel, Sendable {
    /// Stable provider and model identity.
    public let identity: ModelIdentity
    /// Features this handle supports.
    public let capabilities: ModelCapabilities

    private let client: OpenAIClient
    private let modelID: String
    private let options: OpenAIChatOptions

    init(client: OpenAIClient, modelID: String, options: OpenAIChatOptions, capabilities: ModelCapabilities) {
        self.client = client
        self.modelID = modelID
        self.options = options
        self.capabilities = capabilities
        self.identity = ModelIdentity(providerID: client.providerID, modelID: modelID)
    }

    /// Generates one complete chat completion using a single buffered request.
    ///
    /// - Parameter request: Validated portable model request.
    /// - Returns: The complete model step with text, tool calls, finish reason and usage.
    /// - Throws: ``AIError`` or ``CancellationError``.
    public func generate(_ request: ModelRequest) async throws -> ModelStep {
        let context = OpenAIProtocolContext(providerID: identity.providerID, modelID: modelID)
        try preflight(request, streaming: false, context: context)
        let body = try makeBody(request: request, stream: false, context: context)
        let response = try await client.send(endpoint: .chatCompletions, body: body, modelID: modelID)
        let requestID = safeOpenAIRequestID(response.headers["x-request-id"])
        return try parseChatResponse(response.body, context: context.withRequestID(requestID))
    }

    /// Streams one chat completion as normalized incremental events followed by a terminal step.
    ///
    /// The stream requires the `[DONE]` marker and a finish reason; EOF without `[DONE]` fails
    /// with a protocol error.
    ///
    /// - Parameter request: Validated portable model request.
    /// - Returns: A single-consumer stream ending with exactly one `.finish` step on success.
    public func stream(_ request: ModelRequest) -> ModelStepStream {
        ModelStepStream { continuation in
            let task = Task {
                do {
                    try await performStream(request: request, continuation: continuation)
                    continuation.finish()
                } catch let error as AIError {
                    continuation.finish(throwing: OpenAIClient.enriching(error, providerID: self.identity.providerID, modelID: self.identity.modelID))
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: AIError(
                            kind: .transport,
                            message: "The provider stream failed.",
                            providerID: self.identity.providerID,
                            modelID: self.identity.modelID
                        ))
                    }
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
    }

    private func preflight(_ request: ModelRequest, streaming: Bool, context: OpenAIProtocolContext) throws {
        try client.validateConfiguration(modelID: modelID)
        try validateOpenAIRequestParameters(request, context: context)
        if streaming && !capabilities.streaming {
            throw context.unsupported("This model handle does not support streaming.")
        }
        if request.continuation != nil {
            throw context.unsupported("OpenAI Chat Completions does not use continuation envelopes. Use conversation.portable to start a new conversation.")
        }
        try validateOpenAIRequestCapabilities(request, capabilities: capabilities, context: context)
    }

    // MARK: - Request encoding

    private func makeBody(request: ModelRequest, stream: Bool, context: OpenAIProtocolContext) throws -> JSONValue {
        var root: [String: JSONValue] = [
            "model": .string(modelID),
            "messages": .array(try encodeMessages(request, context: context)),
        ]
        if stream {
            root["stream"] = .bool(true)
            if options.streamedUsage {
                root["stream_options"] = .object(["include_usage": .bool(true)])
            }
        }
        if let temperature = request.temperature {
            root["temperature"] = .number(temperature)
        }
        if let topP = request.topP {
            root["top_p"] = .number(topP)
        }
        if let maxOutputTokens = request.maxOutputTokens {
            let field = client.providerID == OpenAIProvider.openAIProviderID ? "max_completion_tokens" : "max_tokens"
            root[field] = .number(Double(maxOutputTokens))
        }
        if !request.stopSequences.isEmpty {
            root["stop"] = .array(request.stopSequences.map { .string($0) })
        }
        if !request.tools.isEmpty {
            root["tools"] = .array(try encodeTools(request.tools, context: context))
        }
        if case .structured(let name, let schema) = request.output {
            let formatName = try validatedOpenAISchemaName(name, context: context)
            var format: [String: JSONValue] = [
                "name": .string(formatName),
            ]
            if options.strictSchemas {
                try requireObjectRoot(
                    schema,
                    context: context,
                    kind: .unsupportedCapability,
                    message: "OpenAI structured output requires a root .object schema."
                )
                format["strict"] = .bool(true)
                format["schema"] = try lowerOpenAIStrictSchema(schema, context: context)
            } else {
                try schema.validateSchema()
                format["schema"] = schema.jsonSchema
            }
            root["response_format"] = .object([
                "type": .string("json_schema"),
                "json_schema": .object(format),
            ])
        }
        return .object(root)
    }

    private func encodeTools(_ tools: [ToolDescriptor], context: OpenAIProtocolContext) throws -> [JSONValue] {
        var encoded: [JSONValue] = []
        for tool in tools {
            let name = try validatedOpenAIToolName(tool.name, context: context)
            try requireObjectRoot(
                tool.schema,
                context: context,
                kind: .configuration,
                message: "Tool '\(name)' must use a root .object schema for OpenAI."
            )
            var function: [String: JSONValue] = [
                "name": .string(name),
                "description": .string(tool.description),
            ]
            if options.strictSchemas {
                function["strict"] = .bool(true)
                function["parameters"] = try lowerOpenAIStrictSchema(tool.schema, context: context)
            } else {
                function["parameters"] = tool.schema.jsonSchema
            }
            encoded.append(.object([
                "type": .string("function"),
                "function": .object(function),
            ]))
        }
        return encoded
    }

    private func encodeMessages(_ request: ModelRequest, context: OpenAIProtocolContext) throws -> [JSONValue] {
        var result: [JSONValue] = []
        if let instructions = request.instructions, !instructions.isEmpty {
            result.append(.object(["role": .string("system"), "content": .string(instructions)]))
        }
        for message in request.messages {
            switch message.role {
            case .user:
                result.append(contentsOf: try encodeUserMessage(message, context: context))
            case .assistant:
                result.append(try encodeAssistantMessage(message, context: context))
            }
        }
        guard !result.isEmpty else {
            throw context.configuration("The chat request does not contain any messages.")
        }
        return result
    }

    private func encodeUserMessage(_ message: ModelMessage, context: OpenAIProtocolContext) throws -> [JSONValue] {
        var result: [JSONValue] = []
        var pendingText: String?
        var sawText = false
        for part in message.parts {
            switch part {
            case .text(let text):
                sawText = true
                pendingText = (pendingText ?? "") + text
            case .toolResult(let toolResult):
                if sawText, let text = pendingText {
                    result.append(.object(["role": .string("user"), "content": .string(text)]))
                    pendingText = nil
                    sawText = false
                }
                guard !toolResult.callID.isEmpty else {
                    throw context.configuration("Tool results must carry a non-empty call ID.")
                }
                let content: String
                do {
                    content = try toolResult.modelContent()
                } catch {
                    throw context.configuration("A tool result could not be encoded for the model.")
                }
                result.append(.object([
                    "role": .string("tool"),
                    "tool_call_id": .string(toolResult.callID),
                    "content": .string(content),
                ]))
            case .toolCall:
                throw context.configuration("Tool calls must appear in an assistant message, not a user message.")
            }
        }
        if sawText, let text = pendingText {
            result.append(.object(["role": .string("user"), "content": .string(text)]))
        }
        return result
    }

    private func encodeAssistantMessage(_ message: ModelMessage, context: OpenAIProtocolContext) throws -> JSONValue {
        var text = ""
        var toolCalls: [JSONValue] = []
        for part in message.parts {
            switch part {
            case .text(let value):
                text += value
            case .toolCall(let call):
                guard !call.callID.isEmpty else {
                    throw context.configuration("Tool calls must carry a non-empty call ID.")
                }
                guard !call.name.isEmpty else {
                    throw context.configuration("Tool calls must carry a non-empty name.")
                }
                let arguments: String
                do {
                    arguments = try call.arguments.encodedString(sortedKeys: true)
                } catch {
                    throw context.configuration("Tool call arguments could not be encoded as JSON.")
                }
                toolCalls.append(.object([
                    "id": .string(call.callID),
                    "type": .string("function"),
                    "function": .object([
                        "name": .string(call.name),
                        "arguments": .string(arguments),
                    ]),
                ]))
            case .toolResult:
                throw context.configuration("Tool results must appear in a user message, not an assistant message.")
            }
        }
        var object: [String: JSONValue] = ["role": .string("assistant")]
        if toolCalls.isEmpty {
            object["content"] = .string(text)
        } else {
            object["content"] = text.isEmpty ? .null : .string(text)
            object["tool_calls"] = .array(toolCalls)
        }
        return .object(object)
    }

    // MARK: - Response parsing

    private func mapChatFinishReason(_ raw: String) -> FinishReason {
        switch raw {
        case "stop":
            return .stop
        case "length":
            return .length
        case "tool_calls", "function_call":
            return .toolCalls
        case "content_filter":
            return .contentFilter
        default:
            return .unknown(raw)
        }
    }

    private func parseChatUsage(_ root: [String: JSONValue], context: OpenAIProtocolContext) throws -> TokenUsage {
        guard let usage = try context.optionalObject(root, "usage", path: "") else {
            return TokenUsage()
        }
        let inputTokens = try context.optionalInt(usage, "prompt_tokens", path: "/usage")
        let outputTokens = try context.optionalInt(usage, "completion_tokens", path: "/usage")
        let totalTokens = try context.optionalInt(usage, "total_tokens", path: "/usage")
        let promptDetails = try context.optionalObject(usage, "prompt_tokens_details", path: "/usage")
        let cachedTokens = try promptDetails.flatMap { try context.optionalInt($0, "cached_tokens", path: "/usage/prompt_tokens_details") }
        let completionDetails = try context.optionalObject(usage, "completion_tokens_details", path: "/usage")
        let reasoningTokens = try completionDetails.flatMap { try context.optionalInt($0, "reasoning_tokens", path: "/usage/completion_tokens_details") }
        return TokenUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            totalTokens: totalTokens,
            cachedInputTokens: cachedTokens,
            reasoningTokens: reasoningTokens
        )
    }

    private func resolveChatFinishReason(
        rawFinish: FinishReason,
        toolCalls: [ToolCall],
        refusalDetected: Bool,
        context: OpenAIProtocolContext
    ) throws -> FinishReason {
        if !toolCalls.isEmpty {
            switch rawFinish {
            case .stop, .toolCalls:
                return .toolCalls
            case .length, .contentFilter:
                throw context.malformed("\(context.displayName) chat completion ended with an incomplete finish reason while proposing tool calls.")
            case .refusal:
                throw context.malformed("\(context.displayName) chat completion contained both a refusal and tool calls.")
            case .unknown:
                throw context.malformed("\(context.displayName) chat completion ended with an unrecognized finish reason while proposing tool calls.")
            default:
                return .toolCalls
            }
        }
        if rawFinish == .toolCalls {
            throw context.malformed("\(context.displayName) chat completion finished with a tool-call reason but proposed no tool calls.")
        }
        if refusalDetected && rawFinish == .stop {
            return .refusal
        }
        return rawFinish
    }

    private func parseChatResponse(_ data: Data, context: OpenAIProtocolContext) throws -> ModelStep {
        let rootValue = try parseOpenAIJSON(data, context: context, description: "chat completion response")
        let root = try context.requiredObject(rootValue, path: "", "Chat completion")
        let choice = try selectChoiceZero(root, context: context)
        let messagePath = choice.path + "/message"
        guard let messageValue = choice.value["message"] else {
            throw context.malformed("\(context.displayName) chat completion choice is missing its message.", path: messagePath)
        }
        let message = try context.requiredObject(messageValue, path: messagePath, "Choice message")
        let content = try context.optionalString(message, "content", path: messagePath)
        let refusal = try context.optionalString(message, "refusal", path: messagePath)
        let refusalDetected = !(refusal ?? "").isEmpty
        let text = (content ?? "") + (refusalDetected ? (refusal ?? "") : "")

        var toolCalls: [ToolCall] = []
        if let toolCallsValue = message["tool_calls"], !isJSONNull(toolCallsValue) {
            let values = try context.requiredArray(toolCallsValue, path: messagePath + "/tool_calls", "Tool calls")
            var seenIDs = Set<String>()
            for (index, value) in values.enumerated() {
                let path = messagePath + "/tool_calls/\(index)"
                let toolCall = try context.requiredObject(value, path: path, "Tool call")
                if let type = try context.optionalString(toolCall, "type", path: path), type != "function" {
                    throw context.malformed("\(context.displayName) chat completion contained an unsupported tool call type.", path: path + "/type")
                }
                let callID = try context.requiredString(toolCall, "id", path: path)
                guard !callID.isEmpty else {
                    throw context.malformed("\(context.displayName) chat completion tool call has an empty id.", path: path + "/id")
                }
                guard seenIDs.insert(callID).inserted else {
                    throw context.malformed("\(context.displayName) chat completion returned duplicate tool call IDs.")
                }
                guard let functionValue = toolCall["function"] else {
                    throw context.malformed("\(context.displayName) chat completion tool call is missing its function object.", path: path + "/function")
                }
                let function = try context.requiredObject(functionValue, path: path + "/function", "Tool call function")
                let name = try context.requiredString(function, "name", path: path + "/function")
                guard !name.isEmpty else {
                    throw context.malformed("\(context.displayName) chat completion tool call has an empty name.", path: path + "/function/name")
                }
                let argumentsString = try context.requiredString(function, "arguments", path: path + "/function")
                let arguments: JSONValue
                do {
                    arguments = try JSONValue(parsing: Data(argumentsString.utf8))
                } catch {
                    throw context.malformed("\(context.displayName) chat completion tool call arguments were not valid JSON.", path: path + "/function/arguments")
                }
                toolCalls.append(ToolCall(callID: callID, name: name, arguments: arguments))
            }
        }

        let rawFinishString = try context.requiredString(choice.value, "finish_reason", path: choice.path)
        let rawFinish = mapChatFinishReason(rawFinishString)
        let finishReason = try resolveChatFinishReason(
            rawFinish: rawFinish,
            toolCalls: toolCalls,
            refusalDetected: refusalDetected,
            context: context
        )
        var parts: [ModelStepPart] = []
        if !text.isEmpty {
            parts.append(.text(text))
        }
        for call in toolCalls {
            parts.append(.toolCall(call))
        }
        let usage = try parseChatUsage(root, context: context)
        return ModelStep(parts: parts, finishReason: finishReason, usage: usage, continuation: nil)
    }

    private func selectChoiceZero(
        _ root: [String: JSONValue],
        context: OpenAIProtocolContext
    ) throws -> (value: [String: JSONValue], path: String) {
        guard let choicesValue = root["choices"], !isJSONNull(choicesValue) else {
            throw context.malformed("\(context.displayName) chat completion is missing its choices array.", path: "/choices")
        }
        let choices = try context.requiredArray(choicesValue, path: "/choices", "Chat completion choices")
        for (index, value) in choices.enumerated() {
            let path = "/choices/\(index)"
            let choice = try context.requiredObject(value, path: path, "Choice")
            let choiceIndex = try context.requiredInt(choice, "index", path: path)
            if choiceIndex == 0 {
                return (choice, path)
            }
        }
        throw context.malformed("\(context.displayName) chat completion response did not contain choice 0.", path: "/choices")
    }

    // MARK: - Streaming

    private struct StreamingToolCall {
        let callID: String
        var name: String?
        var arguments: String
        var started: Bool
    }

    private func performStream(
        request: ModelRequest,
        continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation
    ) async throws {
        let context = OpenAIProtocolContext(providerID: identity.providerID, modelID: modelID)
        try preflight(request, streaming: true, context: context)
        let body = try makeBody(request: request, stream: true, context: context)
        let opened = try await client.openStream(endpoint: .chatCompletions, body: body, modelID: modelID)
        let streamContext = context.withRequestID(opened.requestID)
        var budget = StreamByteBudget(limit: client.streamLimits.maxStepBytes)

        var text = ""
        var refusalText = ""
        var refusalDetected = false
        var toolCalls: [Int: StreamingToolCall] = [:]
        var finishReason: FinishReason?
        var usage = TokenUsage()
        var sawDone = false

        for try await event in opened.response.body.sseEvents(idleTimeout: request.idleTimeout) {
            try Task.checkCancellation()
            let data = event.data
            if data == "[DONE]" {
                sawDone = true
                break
            }
            if data.isEmpty {
                continue
            }
            let parsed = try parseOpenAIJSON(Data(data.utf8), context: streamContext, description: "stream chunk")
            let object = try streamContext.requiredObject(parsed, path: "", "Stream chunk")
            if event.event == "error", object["error"] == nil {
                let status = try streamContext.optionalInt(object, "status", path: "")
                throw streamContext.streamError(
                    code: object["code"]?.stringValue,
                    type: object["type"]?.stringValue,
                    status: status
                )
            }
            if let error = streamContext.inStreamError(from: object) {
                throw error
            }
            if let rawChoices = try streamContext.optionalArray(object, "choices", path: "") {
                for (choiceIndex, choiceValue) in rawChoices.enumerated() {
                    let choicePath = "/choices/\(choiceIndex)"
                    let choice = try streamContext.requiredObject(choiceValue, path: choicePath, "Choice")
                    let index = try streamContext.requiredInt(choice, "index", path: choicePath)
                    guard index == 0 else { continue }
                    if let finish = try streamContext.optionalString(choice, "finish_reason", path: choicePath) {
                        let mapped = mapChatFinishReason(finish)
                        if let existing = finishReason, existing != mapped {
                            throw streamContext.malformed("\(streamContext.displayName) chat completion stream reported conflicting finish reasons.")
                        }
                        finishReason = mapped
                    }
                    let deltaPath = choicePath + "/delta"
                    let delta: [String: JSONValue]
                    if let deltaValue = choice["delta"], !isJSONNull(deltaValue) {
                        delta = try streamContext.requiredObject(deltaValue, path: deltaPath, "Choice delta")
                    } else {
                        delta = [:]
                    }
                    if let content = try streamContext.optionalString(delta, "content", path: deltaPath), !content.isEmpty {
                        try budget.consume(content, providerID: streamContext.providerID, modelID: streamContext.modelID, requestID: streamContext.requestID)
                        text += content
                        try yieldStreamEvent(.textDelta(content), continuation: continuation, context: streamContext)
                    }
                    if let refusal = try streamContext.optionalString(delta, "refusal", path: deltaPath), !refusal.isEmpty {
                        refusalDetected = true
                        try budget.consume(refusal, providerID: streamContext.providerID, modelID: streamContext.modelID, requestID: streamContext.requestID)
                        refusalText += refusal
                        try yieldStreamEvent(.textDelta(refusal), continuation: continuation, context: streamContext)
                    }
                    if let toolCallValues = try streamContext.optionalArray(delta, "tool_calls", path: deltaPath) {
                        for (toolIndex, toolCallValue) in toolCallValues.enumerated() {
                            let toolPath = deltaPath + "/tool_calls/\(toolIndex)"
                            let toolCallObject = try streamContext.requiredObject(toolCallValue, path: toolPath, "Tool call delta")
                            let index = try streamContext.requiredInt(toolCallObject, "index", path: toolPath)
                            guard index >= 0 else {
                                throw streamContext.malformed("\(streamContext.displayName) streamed a tool call delta with a negative index.", path: toolPath + "/index")
                            }
                            if let type = try streamContext.optionalString(toolCallObject, "type", path: toolPath), type != "function" {
                                throw streamContext.malformed("\(streamContext.displayName) stream contained an unsupported tool call type.", path: toolPath + "/type")
                            }
                            let idValue = try streamContext.optionalString(toolCallObject, "id", path: toolPath)
                            let functionObject = try streamContext.optionalObject(toolCallObject, "function", path: toolPath)
                            let nameValue = try functionObject.flatMap { try streamContext.optionalString($0, "name", path: toolPath + "/function") }
                            let argumentsValue = try functionObject.flatMap { try streamContext.optionalString($0, "arguments", path: toolPath + "/function") }

                            var state: StreamingToolCall
                            if let existing = toolCalls[index] {
                                state = existing
                                if let idValue, idValue != existing.callID {
                                    throw streamContext.malformed("\(streamContext.displayName) streamed a tool call delta that changed its id.", path: toolPath + "/id")
                                }
                            } else {
                                guard let idValue, !idValue.isEmpty else {
                                    throw streamContext.malformed("\(streamContext.displayName) streamed a tool call delta without an id.", path: toolPath + "/id")
                                }
                                state = StreamingToolCall(callID: idValue, name: nil, arguments: "", started: false)
                            }
                            if let nameValue, !nameValue.isEmpty {
                                if let existingName = state.name, existingName != nameValue {
                                    throw streamContext.malformed("\(streamContext.displayName) streamed a tool call delta that changed its function name.", path: toolPath + "/function/name")
                                }
                                state.name = nameValue
                            }
                            if !state.started, let name = state.name {
                                state.started = true
                                try yieldStreamEvent(
                                    .toolInputStarted(ToolInputStarted(callID: state.callID, name: name)),
                                    continuation: continuation,
                                    context: streamContext
                                )
                            }
                            if let argumentsValue, !argumentsValue.isEmpty {
                                guard state.started else {
                                    throw streamContext.malformed("\(streamContext.displayName) streamed tool call arguments before the function name.", path: toolPath + "/function/arguments")
                                }
                                try budget.consume(argumentsValue, providerID: streamContext.providerID, modelID: streamContext.modelID, requestID: streamContext.requestID)
                                state.arguments += argumentsValue
                                try yieldStreamEvent(
                                    .toolInputDelta(ToolInputDelta(callID: state.callID, delta: argumentsValue)),
                                    continuation: continuation,
                                    context: streamContext
                                )
                            }
                            toolCalls[index] = state
                        }
                    }
                }
            } else if object["usage"] == nil || isJSONNull(object["usage"] ?? .null) {
                throw streamContext.malformed("\(streamContext.displayName) stream chunk is missing its choices array.", path: "/choices")
            }
            if object["usage"] != nil, !isJSONNull(object["usage"] ?? .null) {
                usage = try parseChatUsage(object, context: streamContext)
            }
        }
        if Task.isCancelled {
            throw CancellationError()
        }
        guard sawDone else {
            throw streamContext.malformed("\(streamContext.displayName) chat completion stream ended without [DONE].")
        }
        guard let recordedFinish = finishReason else {
            throw streamContext.malformed("\(streamContext.displayName) chat completion stream ended without a finish_reason.")
        }
        var finalCalls: [ToolCall] = []
        var seenIDs = Set<String>()
        for index in toolCalls.keys.sorted() {
            guard let state = toolCalls[index] else { continue }
            guard let name = state.name, !name.isEmpty else {
                throw streamContext.malformed("\(streamContext.displayName) streamed tool call is missing its function name.")
            }
            guard seenIDs.insert(state.callID).inserted else {
                throw streamContext.malformed("\(streamContext.displayName) stream returned duplicate tool call IDs.")
            }
            guard !state.arguments.isEmpty else {
                throw streamContext.malformed("\(streamContext.displayName) streamed tool call arguments were not valid JSON.")
            }
            let arguments: JSONValue
            do {
                arguments = try JSONValue(parsing: Data(state.arguments.utf8))
            } catch {
                throw streamContext.malformed("\(streamContext.displayName) streamed tool call arguments were not valid JSON.")
            }
            finalCalls.append(ToolCall(callID: state.callID, name: name, arguments: arguments))
        }
        let finish = try resolveChatFinishReason(
            rawFinish: recordedFinish,
            toolCalls: finalCalls,
            refusalDetected: refusalDetected,
            context: streamContext
        )
        let finalText = text + refusalText
        var parts: [ModelStepPart] = []
        if !finalText.isEmpty {
            parts.append(.text(finalText))
        }
        for call in finalCalls {
            parts.append(.toolCall(call))
        }
        let step = ModelStep(parts: parts, finishReason: finish, usage: usage, continuation: nil)
        try yieldStreamEvent(.finish(step), continuation: continuation, context: streamContext)
    }

    private func yieldStreamEvent(
        _ event: ModelStreamEvent,
        continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation,
        context: OpenAIProtocolContext
    ) throws {
        switch continuation.yield(event) {
        case .enqueued:
            return
        case .dropped:
            throw AIError(
                kind: .streamCapacity,
                message: "The model stream buffer overflowed because the consumer was too slow.",
                providerID: context.providerID,
                modelID: context.modelID,
                requestID: context.requestID
            )
        case .terminated:
            throw CancellationError()
        @unknown default:
            throw CancellationError()
        }
    }
}

extension OpenAIChatModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials and request payloads.
    public var description: String {
        "OpenAIChatModel(providerID: \(identity.providerID), modelID: \(identity.modelID))"
    }

    /// A debug description equal to description.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so reflection and dumping never expose credentials.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}
