import Foundation
import SwiftAgentKit

/// A language model handle backed by the OpenAI Responses API.
///
/// Create handles with ``OpenAIProvider/responses(_:options:)``. The handle streams real
/// incremental events, maps function tool calls, supports strict JSON-schema structured output
/// through `text.format`, sends `store: false` by default and preserves ordered response items
/// (including encrypted reasoning context) in a versioned continuation envelope for stateless
/// same-model replay.
public struct OpenAIResponsesModel: LanguageModel, Sendable {
    /// Stable provider and model identity.
    public let identity: ModelIdentity
    /// Features this handle supports: streaming, tools and structured output.
    public let capabilities: ModelCapabilities

    private let client: OpenAIClient
    private let modelID: String
    private let options: OpenAIResponsesOptions

    init(client: OpenAIClient, modelID: String, options: OpenAIResponsesOptions) {
        self.client = client
        self.modelID = modelID
        self.options = options
        self.identity = ModelIdentity(providerID: client.providerID, modelID: modelID)
        self.capabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true)
    }

    /// Generates one complete response using a single buffered Responses API request.
    ///
    /// - Parameter request: Validated portable model request.
    /// - Returns: The complete model step with ordered text and tool-call parts, finish reason,
    ///   usage and a continuation envelope for same-model replay.
    /// - Throws: ``AIError`` or ``CancellationError``.
    public func generate(_ request: ModelRequest) async throws -> ModelStep {
        let context = OpenAIProtocolContext(providerID: identity.providerID, modelID: modelID)
        try preflight(request, context: context)
        let body = try makeBody(request: request, stream: false, context: context)
        let response = try await client.send(endpoint: .responses, body: body, modelID: modelID)
        let requestID = safeOpenAIRequestID(response.headers["x-request-id"])
        let responseContext = context.withRequestID(requestID)
        let root = try parseOpenAIJSON(response.body, context: responseContext, description: "response")
        return try parseResponse(root, request: request, context: responseContext)
    }

    /// Streams one response as normalized incremental events followed by a terminal step.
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
                            message: "OpenAI stream failed.",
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

    private func preflight(_ request: ModelRequest, context: OpenAIProtocolContext) throws {
        try client.validateConfiguration(modelID: modelID)
        try validateOpenAIRequestParameters(request, context: context)
        try validateOpenAIRequestCapabilities(request, capabilities: capabilities, context: context)
        if !request.stopSequences.isEmpty {
            throw context.unsupported("OpenAI Responses does not support stop sequences.")
        }
        if let continuation = request.continuation, !continuation.matches(identity) {
            throw context.configuration("The continuation envelope belongs to another model. Use conversation.portable to switch models.")
        }
        if let continuation = request.continuation, continuation.formatVersion != 1 {
            throw context.configuration("The continuation envelope version is not supported by this OpenAI Responses adapter.")
        }
    }

    // MARK: - Request encoding

    private func makeBody(request: ModelRequest, stream: Bool, context: OpenAIProtocolContext) throws -> JSONValue {
        var root: [String: JSONValue] = [
            "model": .string(modelID),
            "store": .bool(options.store),
            "input": .array(try encodeInput(request, context: context)),
        ]
        if let instructions = request.instructions, !instructions.isEmpty {
            root["instructions"] = .string(instructions)
        }
        if let temperature = request.temperature {
            root["temperature"] = .number(temperature)
        }
        if let topP = request.topP {
            root["top_p"] = .number(topP)
        }
        if let maxOutputTokens = request.maxOutputTokens {
            root["max_output_tokens"] = .number(Double(maxOutputTokens))
        }
        if options.includeEncryptedReasoning {
            root["include"] = .array([.string("reasoning.encrypted_content")])
        }
        if stream {
            root["stream"] = .bool(true)
        }
        if !request.tools.isEmpty {
            root["tools"] = .array(try encodeTools(request.tools, context: context))
        }
        if case .structured(let name, let schema) = request.output {
            let formatName = try validatedOpenAISchemaName(name, context: context)
            try requireObjectRoot(
                schema,
                context: context,
                kind: .unsupportedCapability,
                message: "OpenAI structured output requires a root .object schema."
            )
            let lowered = try lowerOpenAIStrictSchema(schema, context: context)
            root["text"] = .object([
                "format": .object([
                    "type": .string("json_schema"),
                    "name": .string(formatName),
                    "strict": .bool(true),
                    "schema": lowered,
                ]),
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
            let parameters = try lowerOpenAIStrictSchema(tool.schema, context: context)
            encoded.append(.object([
                "type": .string("function"),
                "name": .string(name),
                "description": .string(tool.description),
                "parameters": parameters,
                "strict": .bool(true),
            ]))
        }
        return encoded
    }

    private func encodeInput(_ request: ModelRequest, context: OpenAIProtocolContext) throws -> [JSONValue] {
        guard let continuation = request.continuation else {
            return try encodePortableMessages(request.messages, context: context)
        }
        let payload = try decodeResponsesContinuationPayload(continuation.payload, context: context)
        let messages = request.messages
        guard payload.anchor <= messages.count else {
            throw context.configuration("The conversation does not match its OpenAI continuation envelope. Use conversation.portable to start a new provider conversation.")
        }
        let replayed: OutputItemsResult
        do {
            replayed = try parseOutputItems(payload.items, context: context)
        } catch {
            throw context.configuration("The continuation envelope does not contain replayable OpenAI response items.")
        }
        let expectedAssistantParts = portableAssistantParts(from: replayed.parts)
        if !expectedAssistantParts.isEmpty {
            guard messages.count > payload.anchor else {
                throw context.configuration("The conversation does not match its OpenAI continuation envelope. Use conversation.portable to start a new provider conversation.")
            }
            let candidate = messages[payload.anchor]
            guard candidate.role == .assistant, candidate.parts == expectedAssistantParts else {
                throw context.configuration("The conversation does not match its OpenAI continuation envelope. Use conversation.portable to start a new provider conversation.")
            }
        }
        var items = try encodePortableMessages(Array(messages[0..<payload.anchor]), context: context)
        items.append(contentsOf: payload.items)
        let remainderStart = expectedAssistantParts.isEmpty ? payload.anchor : payload.anchor + 1
        if remainderStart < messages.count {
            items.append(contentsOf: try encodePortableMessages(Array(messages[remainderStart...]), context: context))
        }
        return items
    }

    private func encodePortableMessages(_ messages: [ModelMessage], context: OpenAIProtocolContext) throws -> [JSONValue] {
        var items: [JSONValue] = []
        for message in messages {
            items.append(contentsOf: try encodePortableMessage(message, context: context))
        }
        return items
    }

    private func encodePortableMessage(_ message: ModelMessage, context: OpenAIProtocolContext) throws -> [JSONValue] {
        switch message.role {
        case .user:
            return try encodeUserMessage(message, context: context)
        case .assistant:
            return try encodeAssistantMessage(message, context: context)
        }
    }

    private func encodeUserMessage(_ message: ModelMessage, context: OpenAIProtocolContext) throws -> [JSONValue] {
        var items: [JSONValue] = []
        var pendingText: String?
        func flushText() {
            if let text = pendingText {
                items.append(.object(["role": .string("user"), "content": .string(text)]))
                pendingText = nil
            }
        }
        for part in message.parts {
            switch part {
            case .text(let text):
                pendingText = (pendingText ?? "") + text
            case .toolCall:
                throw context.configuration("Tool calls must appear in an assistant message, not a user message.")
            case .toolResult(let result):
                flushText()
                guard !result.callID.isEmpty else {
                    throw context.configuration("Tool results must carry a non-empty call ID.")
                }
                let content: String
                do {
                    content = try result.modelContent()
                } catch {
                    throw context.configuration("A tool result could not be encoded for the model.")
                }
                items.append(.object([
                    "type": .string("function_call_output"),
                    "call_id": .string(result.callID),
                    "output": .string(content),
                ]))
            }
        }
        flushText()
        return items
    }

    private func encodeAssistantMessage(_ message: ModelMessage, context: OpenAIProtocolContext) throws -> [JSONValue] {
        var items: [JSONValue] = []
        var pendingText: String?
        func flushText() {
            if let text = pendingText {
                items.append(.object(["role": .string("assistant"), "content": .string(text)]))
                pendingText = nil
            }
        }
        for part in message.parts {
            switch part {
            case .text(let text):
                pendingText = (pendingText ?? "") + text
            case .toolCall(let call):
                flushText()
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
                items.append(.object([
                    "type": .string("function_call"),
                    "call_id": .string(call.callID),
                    "name": .string(call.name),
                    "arguments": .string(arguments),
                ]))
            case .toolResult:
                throw context.configuration("Tool results must appear in a user message, not an assistant message.")
            }
        }
        flushText()
        return items
    }

    // MARK: - Response parsing

    struct OutputItemsResult {
        var parts: [ModelStepPart]
        var hasToolCalls: Bool
        var refusalDetected: Bool
    }

    func parseOutputItems(_ items: [JSONValue], context: OpenAIProtocolContext) throws -> OutputItemsResult {
        var parts: [ModelStepPart] = []
        var hasToolCalls = false
        var refusalDetected = false
        for (index, item) in items.enumerated() {
            let itemPath = "/output/\(index)"
            let object = try context.requiredObject(item, path: itemPath, "Output item")
            let type = try context.requiredString(object, "type", path: itemPath)
            switch type {
            case "message":
                let role = try context.optionalString(object, "role", path: itemPath)
                if let role, role != "assistant" {
                    throw context.malformed("\(context.displayName) output message item must have role 'assistant'.", path: itemPath + "/role")
                }
                guard object["content"] != nil, !isJSONNull(object["content"] ?? .null) else {
                    throw context.malformed("\(context.displayName) output message item is missing its content.", path: itemPath + "/content")
                }
                let contentItems = try context.requiredArray(object["content"] ?? .null, path: itemPath + "/content", "Output message content")
                var text = ""
                var itemHasRefusal = false
                for (partIndex, partValue) in contentItems.enumerated() {
                    let partPath = itemPath + "/content/\(partIndex)"
                    let part = try context.requiredObject(partValue, path: partPath, "Message content part")
                    let partType = try context.requiredString(part, "type", path: partPath)
                    switch partType {
                    case "output_text":
                        text += try context.requiredString(part, "text", path: partPath)
                    case "refusal":
                        text += try context.requiredString(part, "refusal", path: partPath)
                        itemHasRefusal = true
                    default:
                        throw context.malformed("\(context.displayName) response contained an unsupported message content part type.", path: partPath)
                    }
                }
                if itemHasRefusal {
                    refusalDetected = true
                }
                if !text.isEmpty {
                    parts.append(.text(text))
                }
            case "function_call":
                let callID = try context.requiredString(object, "call_id", path: itemPath)
                guard !callID.isEmpty else {
                    throw context.malformed("\(context.displayName) function call item has an empty call_id.", path: itemPath + "/call_id")
                }
                let name = try context.requiredString(object, "name", path: itemPath)
                guard !name.isEmpty else {
                    throw context.malformed("\(context.displayName) function call item has an empty name.", path: itemPath + "/name")
                }
                let argumentsString = try context.requiredString(object, "arguments", path: itemPath)
                let arguments: JSONValue
                do {
                    arguments = try JSONValue(parsing: Data(argumentsString.utf8))
                } catch {
                    throw context.malformed("\(context.displayName) function call arguments were not valid JSON.", path: itemPath + "/arguments")
                }
                parts.append(.toolCall(ToolCall(callID: callID, name: name, arguments: arguments)))
                hasToolCalls = true
            case "reasoning":
                let reasoningID = try context.requiredString(object, "id", path: itemPath)
                guard !reasoningID.isEmpty else {
                    throw context.malformed("\(context.displayName) reasoning item has an empty id.", path: itemPath + "/id")
                }
            default:
                throw context.malformed("\(context.displayName) response contained an unsupported output item type.", path: itemPath)
            }
        }
        return OutputItemsResult(parts: parts, hasToolCalls: hasToolCalls, refusalDetected: refusalDetected)
    }

    private func portableAssistantParts(from parts: [ModelStepPart]) -> [ContentPart] {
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

    private func parseUsage(_ root: [String: JSONValue], context: OpenAIProtocolContext) throws -> TokenUsage {
        guard let usage = try context.optionalObject(root, "usage", path: "") else {
            return TokenUsage()
        }
        let inputTokens = try context.optionalInt(usage, "input_tokens", path: "/usage")
        let outputTokens = try context.optionalInt(usage, "output_tokens", path: "/usage")
        let totalTokens = try context.optionalInt(usage, "total_tokens", path: "/usage")
        let inputDetails = try context.optionalObject(usage, "input_tokens_details", path: "/usage")
        let cachedTokens = try inputDetails.flatMap { try context.optionalInt($0, "cached_tokens", path: "/usage/input_tokens_details") }
        let outputDetails = try context.optionalObject(usage, "output_tokens_details", path: "/usage")
        let reasoningTokens = try outputDetails.flatMap { try context.optionalInt($0, "reasoning_tokens", path: "/usage/output_tokens_details") }
        return TokenUsage(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            totalTokens: totalTokens,
            cachedInputTokens: cachedTokens,
            reasoningTokens: reasoningTokens
        )
    }

    private func parseResponse(
        _ value: JSONValue,
        request: ModelRequest,
        context: OpenAIProtocolContext
    ) throws -> ModelStep {
        let root = try context.requiredObject(value, path: "", "Response")
        let responseID = safeOpenAIRequestID(root["id"]?.stringValue)
        let responseContext = context.withRequestID(responseID)
        let status = try responseContext.requiredString(root, "status", path: "")
        switch status {
        case "failed":
            let errorObject = try responseContext.optionalObject(root, "error", path: "") ?? [:]
            let code = safeOpenAIIdentifier(errorObject["code"]?.stringValue)
            let type = safeOpenAIIdentifier(errorObject["type"]?.stringValue)
            let mapped = responseContext.streamError(code: code, type: type, status: nil)
            if case .providerRejected = mapped.kind {
                throw responseContext.rejected("\(responseContext.displayName) response failed\(OpenAIClient.errorDetail(code: code, type: type)).")
            }
            throw mapped
        case "cancelled":
            throw responseContext.rejected("\(responseContext.displayName) response was cancelled.")
        case "completed", "incomplete":
            guard root["output"] != nil else {
                throw responseContext.malformed("\(responseContext.displayName) response is missing its output array.", path: "/output")
            }
            let outputItems = try responseContext.requiredArray(root["output"] ?? .null, path: "/output", "Response output")
            let parsed = try parseOutputItems(outputItems, context: responseContext)
            if parsed.hasToolCalls && status == "incomplete" {
                throw responseContext.malformed("\(responseContext.displayName) response was incomplete while proposing tool calls.")
            }
            let finishReason: FinishReason
            if status == "completed" {
                if parsed.hasToolCalls {
                    finishReason = .toolCalls
                } else if parsed.refusalDetected {
                    finishReason = .refusal
                } else {
                    finishReason = .stop
                }
            } else {
                let details = try responseContext.optionalObject(root, "incomplete_details", path: "")
                let reason = try details.flatMap { try responseContext.optionalString($0, "reason", path: "/incomplete_details") }
                guard let reason, !reason.isEmpty else {
                    throw responseContext.malformed("\(responseContext.displayName) incomplete response is missing an incomplete_details.reason.", path: "/incomplete_details/reason")
                }
                switch reason {
                case "max_output_tokens":
                    finishReason = .length
                case "content_filter":
                    finishReason = .contentFilter
                default:
                    finishReason = .unknown(reason)
                }
            }
            let usage = try parseUsage(root, context: responseContext)
            let payload: JSONValue = .object([
                "kind": .string("responses"),
                "version": .number(1),
                "anchor": .number(Double(request.messages.count)),
                "items": .array(outputItems),
            ])
            let continuation = ModelContinuation(
                formatVersion: 1,
                providerID: identity.providerID,
                modelID: identity.modelID,
                payload: payload
            )
            return ModelStep(
                parts: parsed.parts,
                finishReason: finishReason,
                usage: usage,
                continuation: continuation
            )
        default:
            throw responseContext.malformed("\(responseContext.displayName) response had an unrecognized status.", path: "/status")
        }
    }

    // MARK: - Streaming

    private struct StreamedFunctionCall {
        let callID: String
        let name: String
        let itemID: String?
    }

    private func performStream(
        request: ModelRequest,
        continuation: AsyncThrowingStream<ModelStreamEvent, Error>.Continuation
    ) async throws {
        let context = OpenAIProtocolContext(providerID: identity.providerID, modelID: modelID)
        try preflight(request, context: context)
        let body = try makeBody(request: request, stream: true, context: context)
        let opened = try await client.openStream(endpoint: .responses, body: body, modelID: modelID)
        let streamContext = context.withRequestID(opened.requestID)
        var budget = StreamByteBudget(limit: client.streamLimits.maxStepBytes)

        var toolCallsByOutputIndex: [Int: StreamedFunctionCall] = [:]
        var outputIndexByItemID: [String: Int] = [:]
        var startedCallNames: [String: String] = [:]
        var startedCallOrder: [String] = []

        for try await event in opened.response.body.sseEvents(idleTimeout: request.idleTimeout) {
            try Task.checkCancellation()
            let data = event.data
            if data.isEmpty {
                continue
            }
            let parsed = try parseOpenAIJSON(Data(data.utf8), context: streamContext, description: "stream event")
            let object = try streamContext.requiredObject(parsed, path: "", "Stream event")
            let type = try streamContext.requiredString(object, "type", path: "")
            switch type {
            case "error":
                let code = object["code"]?.stringValue
                let status = try streamContext.optionalInt(object, "status", path: "")
                throw streamContext.streamError(code: code, type: nil, status: status)
            case "response.output_item.added":
                let outputIndex = try streamContext.requiredInt(object, "output_index", path: "")
                guard let itemValue = object["item"] else {
                    throw streamContext.malformed("\(streamContext.displayName) stream event is missing its item.", path: "/item")
                }
                let item = try streamContext.requiredObject(itemValue, path: "/item", "Output item")
                let itemType = try streamContext.requiredString(item, "type", path: "/item")
                if itemType == "function_call" {
                    guard toolCallsByOutputIndex[outputIndex] == nil else {
                        throw streamContext.malformed("\(streamContext.displayName) stream announced duplicate output item indexes.", path: "/output_index")
                    }
                    let callID = try streamContext.requiredString(item, "call_id", path: "/item")
                    guard !callID.isEmpty else {
                        throw streamContext.malformed("\(streamContext.displayName) function call item has an empty call_id.", path: "/item/call_id")
                    }
                    let name = try streamContext.requiredString(item, "name", path: "/item")
                    guard !name.isEmpty else {
                        throw streamContext.malformed("\(streamContext.displayName) function call item has an empty name.", path: "/item/name")
                    }
                    let itemID = try streamContext.optionalString(item, "id", path: "/item")
                    guard startedCallNames[callID] == nil else {
                        throw streamContext.malformed("\(streamContext.displayName) stream announced duplicate tool call IDs.")
                    }
                    toolCallsByOutputIndex[outputIndex] = StreamedFunctionCall(callID: callID, name: name, itemID: itemID)
                    if let itemID, !itemID.isEmpty {
                        outputIndexByItemID[itemID] = outputIndex
                    }
                    startedCallNames[callID] = name
                    startedCallOrder.append(callID)
                    try yieldStreamEvent(
                        .toolInputStarted(ToolInputStarted(callID: callID, name: name)),
                        continuation: continuation,
                        context: streamContext
                    )
                }
            case "response.function_call_arguments.delta":
                let delta = try streamContext.requiredString(object, "delta", path: "/delta")
                let itemID = try streamContext.optionalString(object, "item_id", path: "")
                let outputIndex = try streamContext.optionalInt(object, "output_index", path: "")
                let state = try resolveStreamedFunctionCall(
                    itemID: itemID,
                    outputIndex: outputIndex,
                    toolCallsByOutputIndex: toolCallsByOutputIndex,
                    outputIndexByItemID: outputIndexByItemID,
                    context: streamContext
                )
                if !delta.isEmpty {
                    try budget.consume(delta, providerID: streamContext.providerID, modelID: streamContext.modelID, requestID: streamContext.requestID)
                    try yieldStreamEvent(
                        .toolInputDelta(ToolInputDelta(callID: state.callID, delta: delta)),
                        continuation: continuation,
                        context: streamContext
                    )
                }
            case "response.output_text.delta", "response.refusal.delta":
                let delta = try streamContext.requiredString(object, "delta", path: "/delta")
                if !delta.isEmpty {
                    try budget.consume(delta, providerID: streamContext.providerID, modelID: streamContext.modelID, requestID: streamContext.requestID)
                    try yieldStreamEvent(.textDelta(delta), continuation: continuation, context: streamContext)
                }
            case "response.completed", "response.incomplete":
                guard let responseValue = object["response"] else {
                    throw streamContext.malformed("\(streamContext.displayName) terminal stream event is missing its response object.", path: "/response")
                }
                let step = try parseResponse(responseValue, request: request, context: streamContext)
                try verifyStreamedToolCalls(
                    startedNames: startedCallNames,
                    startedOrder: startedCallOrder,
                    step: step,
                    context: streamContext
                )
                try yieldStreamEvent(.finish(step), continuation: continuation, context: streamContext)
                return
            case "response.failed":
                guard let responseValue = object["response"] else {
                    throw streamContext.malformed("\(streamContext.displayName) failed stream event is missing its response object.", path: "/response")
                }
                let responseObject = try streamContext.requiredObject(responseValue, path: "/response", "Response")
                let errorObject = try streamContext.optionalObject(responseObject, "error", path: "/response") ?? [:]
                let code = safeOpenAIIdentifier(errorObject["code"]?.stringValue)
                let errorType = safeOpenAIIdentifier(errorObject["type"]?.stringValue)
                let mapped = streamContext.streamError(code: code, type: errorType, status: nil)
                if case .providerRejected = mapped.kind {
                    throw streamContext.rejected("\(streamContext.displayName) response failed\(OpenAIClient.errorDetail(code: code, type: errorType)).")
                }
                throw mapped
            default:
                // Known lifecycle, content-part, reasoning and done events are ignored; the terminal
                // response payload is authoritative.
                continue
            }
        }
        if Task.isCancelled {
            throw CancellationError()
        }
        throw streamContext.malformed("\(streamContext.displayName) stream ended without a terminal response event.")
    }

    private func resolveStreamedFunctionCall(
        itemID: String?,
        outputIndex: Int?,
        toolCallsByOutputIndex: [Int: StreamedFunctionCall],
        outputIndexByItemID: [String: Int],
        context: OpenAIProtocolContext
    ) throws -> StreamedFunctionCall {
        if let outputIndex {
            guard let state = toolCallsByOutputIndex[outputIndex] else {
                throw context.malformed("\(context.displayName) streamed a function call argument delta for an unknown output item.", path: "/output_index")
            }
            if let itemID, let stateItemID = state.itemID, !itemID.isEmpty, itemID != stateItemID {
                throw context.malformed("\(context.displayName) streamed a function call argument delta with a mismatched item ID.", path: "/item_id")
            }
            return state
        }
        if let itemID, let index = outputIndexByItemID[itemID], let state = toolCallsByOutputIndex[index] {
            return state
        }
        throw context.malformed("\(context.displayName) streamed a function call argument delta for an unknown output item.")
    }

    private func verifyStreamedToolCalls(
        startedNames: [String: String],
        startedOrder: [String],
        step: ModelStep,
        context: OpenAIProtocolContext
    ) throws {
        let calls = step.toolCalls
        for callID in startedOrder {
            guard let name = startedNames[callID] else { continue }
            guard let call = calls.first(where: { $0.callID == callID }), call.name == name else {
                throw context.malformed("\(context.displayName) streamed a function call that was missing or changed in the terminal response.")
            }
        }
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

extension OpenAIResponsesModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials and request payloads.
    public var description: String {
        "OpenAIResponsesModel(providerID: \(identity.providerID), modelID: \(identity.modelID))"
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
