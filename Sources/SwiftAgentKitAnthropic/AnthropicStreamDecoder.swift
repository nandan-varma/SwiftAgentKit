import Foundation
import SwiftAgentKit

/// Incrementally decodes Anthropic Messages Server-Sent Events into normalized stream events
/// and the authoritative terminal model step.
struct AnthropicStreamDecoder {
    private let identity: ModelIdentity
    private let requestID: String?
    private var messageStarted = false
    private var finished = false
    private var blocks: [Int: StreamingBlock] = [:]
    private var blockOrder: [Int] = []
    private var stopReason: String?
    private var usage = AnthropicUsageAccumulator()
    private var seenToolCallIDs = Set<String>()
    private var budget: StreamByteBudget

    /// Creates a decoder scoped to one streamed model step.
    init(modelID: String, requestID: String?, streamLimits: StreamLimits = .default) {
        self.identity = ModelIdentity(providerID: AnthropicProvider.providerID, modelID: modelID)
        self.requestID = requestID
        self.budget = StreamByteBudget(limit: streamLimits.maxStepBytes)
    }

    /// Whether the terminal `message_stop` event has been consumed.
    var isFinished: Bool {
        finished
    }

    /// Consumes one SSE event and returns the normalized events it produces.
    ///
    /// - Parameter event: One parsed Server-Sent Event frame.
    /// - Returns: Zero or more normalized events; `message_stop` produces the single terminal
    ///   `finish` event.
    /// - Throws: An `AIError` for provider error events, invalid framing, malformed JSON or
    ///   contract violations.
    mutating func consume(_ event: SSEEvent) throws -> [ModelStreamEvent] {
        guard !finished else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream emitted an event after message_stop.",
                identity: identity,
                requestID: requestID
            )
        }
        let root: JSONValue
        do {
            root = try JSONValue(parsing: Data(event.data.utf8))
        } catch {
            throw AnthropicErrors.protocolError(
                "Anthropic stream event data was not valid JSON.",
                identity: identity,
                requestID: requestID
            )
        }
        guard case .object(let object) = root, let type = object["type"]?.stringValue else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream event was missing a type.",
                identity: identity,
                requestID: requestID
            )
        }
        if let eventName = event.event, eventName != type {
            throw AnthropicErrors.protocolError(
                "Anthropic SSE event name did not match its payload type.",
                identity: identity,
                requestID: requestID
            )
        }
        switch type {
        case "message_start":
            return try consumeMessageStart(object)
        case "content_block_start":
            return try consumeContentBlockStart(object)
        case "content_block_delta":
            return try consumeContentBlockDelta(object)
        case "content_block_stop":
            return try consumeContentBlockStop(object)
        case "message_delta":
            return try consumeMessageDelta(object)
        case "message_stop":
            return try consumeMessageStop()
        case "ping":
            return []
        case "error":
            return try consumeErrorEvent(object)
        default:
            let label = AnthropicErrors.safeToken(type).map { " (\($0))" } ?? ""
            throw AnthropicErrors.protocolError(
                "Anthropic stream contained an unsupported event type\(label).",
                identity: identity,
                requestID: requestID
            )
        }
    }

    private mutating func consumeMessageStart(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        guard !messageStarted else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream sent message_start more than once.",
                identity: identity,
                requestID: requestID
            )
        }
        guard let messageValue = object["message"], case .object(let message) = messageValue else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream message_start was missing its message object.",
                identity: identity,
                requestID: requestID
            )
        }
        if let type = message["type"] {
            guard type.stringValue == "message" else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream message_start had an unexpected message type.",
                    identity: identity,
                    requestID: requestID
                )
            }
        }
        if let role = message["role"] {
            guard role.stringValue == "assistant" else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream message_start had an unexpected role.",
                    identity: identity,
                    requestID: requestID
                )
            }
        }
        guard let usageValue = message["usage"] else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream message_start was missing usage.",
                identity: identity,
                requestID: requestID
            )
        }
        let startUsage = try AnthropicUsageParser.parse(
            usageValue,
            requireInput: true,
            requireOutput: true,
            identity: identity,
            requestID: requestID
        )
        usage.merge(startUsage)
        messageStarted = true
        return []
    }

    private mutating func consumeContentBlockStart(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        guard messageStarted else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream started a content block before message_start.",
                identity: identity,
                requestID: requestID
            )
        }
        let index = try requireIndex(object)
        guard blocks[index] == nil else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream started content block index \(index) more than once.",
                identity: identity,
                requestID: requestID
            )
        }
        guard let contentValue = object["content_block"], case .object(let content) = contentValue,
              let blockType = content["type"]?.stringValue
        else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream content_block_start was missing its content block.",
                identity: identity,
                requestID: requestID
            )
        }
        var record: StreamingBlock
        var emitted: [ModelStreamEvent] = []
        switch blockType {
        case "text":
            guard let initialText = content["text"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream text block was missing initial text.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(initialText, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record = StreamingBlock(kind: .text, text: initialText)
            if !initialText.isEmpty {
                emitted.append(.textDelta(initialText))
            }

        case "tool_use":
            guard let callID = content["id"]?.stringValue, !callID.isEmpty,
                  let name = content["name"]?.stringValue, !name.isEmpty
            else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream tool_use block was missing an id or name.",
                    identity: identity,
                    requestID: requestID
                )
            }
            var initialInput: JSONValue?
            if let input = content["input"] {
                guard case .object = input else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream tool_use input was not a JSON object.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                initialInput = input
            }
            guard seenToolCallIDs.insert(callID).inserted else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream contained duplicate tool call IDs.",
                    identity: identity,
                    requestID: requestID
                )
            }
            if let initialInput {
                let encoded = try initialInput.encodedString(sortedKeys: true)
                try budget.consume(encoded, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            }
            record = StreamingBlock(kind: .toolUse, toolCallID: callID, toolName: name, initialInput: initialInput)
            emitted.append(.toolInputStarted(ToolInputStarted(callID: callID, name: name)))

        case "thinking":
            let initialThinking: String
            if let rawThinking = content["thinking"] {
                guard let value = rawThinking.stringValue else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream thinking block had malformed initial thinking.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                initialThinking = value
            } else {
                initialThinking = ""
            }
            let initialSignature: String
            if let rawSignature = content["signature"] {
                guard let value = rawSignature.stringValue else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream thinking block had a malformed initial signature.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                initialSignature = value
            } else {
                initialSignature = ""
            }
            try budget.consume(initialThinking, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            try budget.consume(initialSignature, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record = StreamingBlock(kind: .thinking, thinking: initialThinking, signature: initialSignature)

        case "redacted_thinking":
            guard let redacted = content["data"]?.stringValue, !redacted.isEmpty else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream redacted_thinking block was malformed.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(redacted, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record = StreamingBlock(kind: .redactedThinking, redactedData: redacted)

        default:
            let label = AnthropicErrors.safeToken(blockType).map { " (\($0))" } ?? ""
            throw AnthropicErrors.protocolError(
                "Anthropic stream contained an unsupported content block type\(label).",
                identity: identity,
                requestID: requestID
            )
        }
        blocks[index] = record
        blockOrder.append(index)
        return emitted
    }

    private mutating func consumeContentBlockDelta(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        let index = try requireIndex(object)
        guard var record = blocks[index] else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream referenced content block index \(index) before it started.",
                identity: identity,
                requestID: requestID
            )
        }
        guard record.isOpen else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream referenced content block index \(index) after it stopped.",
                identity: identity,
                requestID: requestID
            )
        }
        guard let deltaValue = object["delta"], case .object(let delta) = deltaValue,
              let deltaType = delta["type"]?.stringValue
        else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream content_block_delta was malformed.",
                identity: identity,
                requestID: requestID
            )
        }
        switch deltaType {
        case "text_delta":
            guard record.kind == .text else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream sent a text delta for a non-text content block.",
                    identity: identity,
                    requestID: requestID
                )
            }
            guard let text = delta["text"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream text_delta was missing text.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(text, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record.text += text
            blocks[index] = record
            return [.textDelta(text)]

        case "input_json_delta":
            guard record.kind == .toolUse, let callID = record.toolCallID else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream sent input_json_delta for a non-tool content block.",
                    identity: identity,
                    requestID: requestID
                )
            }
            guard let partial = delta["partial_json"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream input_json_delta was missing partial_json.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(partial, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record.partialJSON += partial
            blocks[index] = record
            return [.toolInputDelta(ToolInputDelta(callID: callID, delta: partial))]

        case "thinking_delta":
            guard record.kind == .thinking else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream sent thinking_delta for a non-thinking content block.",
                    identity: identity,
                    requestID: requestID
                )
            }
            guard let thinking = delta["thinking"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream thinking_delta was missing thinking.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(thinking, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record.thinking += thinking
            blocks[index] = record
            return []

        case "signature_delta":
            guard record.kind == .thinking else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream sent signature_delta for a non-thinking content block.",
                    identity: identity,
                    requestID: requestID
                )
            }
            guard let signature = delta["signature"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream signature_delta was missing signature.",
                    identity: identity,
                    requestID: requestID
                )
            }
            try budget.consume(signature, providerID: identity.providerID, modelID: identity.modelID, requestID: requestID)
            record.signature += signature
            blocks[index] = record
            return []

        case "citations_delta":
            guard record.kind == .text else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream sent citations_delta for a non-text content block.",
                    identity: identity,
                    requestID: requestID
                )
            }
            return []

        default:
            let label = AnthropicErrors.safeToken(deltaType).map { " (\($0))" } ?? ""
            throw AnthropicErrors.protocolError(
                "Anthropic stream contained an unsupported content block delta type\(label).",
                identity: identity,
                requestID: requestID
            )
        }
    }

    private mutating func consumeContentBlockStop(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        let index = try requireIndex(object)
        guard var record = blocks[index] else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream stopped content block index \(index) before it started.",
                identity: identity,
                requestID: requestID
            )
        }
        guard record.isOpen else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream stopped content block index \(index) more than once.",
                identity: identity,
                requestID: requestID
            )
        }
        switch record.kind {
        case .toolUse:
            if record.partialJSON.isEmpty {
                record.arguments = record.initialInput ?? .object([:])
            } else {
                let parsed: JSONValue
                do {
                    parsed = try JSONValue(parsing: record.partialJSON)
                } catch {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream tool call arguments were not valid JSON.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                guard case .object = parsed else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream tool call arguments were not a JSON object.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                record.arguments = parsed
            }

        case .thinking:
            guard !record.signature.isEmpty else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream thinking block ended without a signature.",
                    identity: identity,
                    requestID: requestID
                )
            }

        case .text, .redactedThinking:
            break
        }
        record.isOpen = false
        blocks[index] = record
        return []
    }

    private mutating func consumeMessageDelta(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        guard messageStarted else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream sent message_delta before message_start.",
                identity: identity,
                requestID: requestID
            )
        }
        guard let deltaValue = object["delta"], case .object(let delta) = deltaValue else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream message_delta was missing delta.",
                identity: identity,
                requestID: requestID
            )
        }
        if let stopValue = delta["stop_reason"] {
            if case .null = stopValue {
                // A null stop_reason is tolerated here; message_stop requires a resolved reason.
            } else if let raw = stopValue.stringValue {
                stopReason = raw
            } else {
                throw AnthropicErrors.protocolError(
                    "Anthropic stream message_delta stop_reason was malformed.",
                    identity: identity,
                    requestID: requestID
                )
            }
        }
        guard let usageValue = object["usage"] else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream message_delta was missing usage.",
                identity: identity,
                requestID: requestID
            )
        }
        let deltaUsage = try AnthropicUsageParser.parse(
            usageValue,
            requireInput: false,
            requireOutput: true,
            identity: identity,
            requestID: requestID
        )
        usage.merge(deltaUsage)
        return []
    }

    private mutating func consumeMessageStop() throws -> [ModelStreamEvent] {
        guard messageStarted else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream sent message_stop before message_start.",
                identity: identity,
                requestID: requestID
            )
        }
        guard let stopReason else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream stopped without a stop reason.",
                identity: identity,
                requestID: requestID
            )
        }
        guard !blocks.values.contains(where: { $0.isOpen }) else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream stopped with an open content block.",
                identity: identity,
                requestID: requestID
            )
        }

        var parts: [ModelStepPart] = []
        var thinkingBlocks: [JSONValue] = []
        for index in blockOrder.sorted() {
            guard let block = blocks[index] else { continue }
            switch block.kind {
            case .text:
                parts.append(.text(block.text))
            case .toolUse:
                guard let callID = block.toolCallID, let name = block.toolName, let arguments = block.arguments else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream tool call block was incomplete.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                parts.append(.toolCall(ToolCall(callID: callID, name: name, arguments: arguments)))
            case .thinking:
                guard !block.signature.isEmpty else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream thinking block ended without a signature.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                thinkingBlocks.append(.object([
                    "type": .string("thinking"),
                    "thinking": .string(block.thinking),
                    "signature": .string(block.signature),
                ]))
            case .redactedThinking:
                guard let redacted = block.redactedData else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic stream redacted_thinking block was incomplete.",
                        identity: identity,
                        requestID: requestID
                    )
                }
                thinkingBlocks.append(.object([
                    "type": .string("redacted_thinking"),
                    "data": .string(redacted),
                ]))
            }
        }
        let finishReason = AnthropicFinishReason.map(stopReason)
        if finishReason == .toolCalls && !parts.contains(where: { part in
            if case .toolCall = part { return true }
            return false
        }) {
            throw AnthropicErrors.protocolError(
                "Anthropic stream stopped for tool use but contained no tool calls.",
                identity: identity,
                requestID: requestID
            )
        }
        let step = ModelStep(
            parts: parts,
            finishReason: finishReason,
            usage: usage.tokenUsage(),
            continuation: AnthropicContinuation.make(thinkingBlocks: thinkingBlocks, modelID: identity.modelID)
        )
        finished = true
        return [.finish(step)]
    }

    private func consumeErrorEvent(_ object: [String: JSONValue]) throws -> [ModelStreamEvent] {
        guard let errorValue = object["error"], case .object(let errorObject) = errorValue,
              let type = errorObject["type"]?.stringValue, !type.isEmpty
        else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream error event was malformed.",
                identity: identity,
                requestID: requestID
            )
        }
        throw AnthropicErrors.streamError(type: type, identity: identity, requestID: requestID)
    }

    private func requireIndex(_ object: [String: JSONValue]) throws -> Int {
        guard let integer = object["index"]?.integerValue, integer >= 0 else {
            throw AnthropicErrors.protocolError(
                "Anthropic stream event was missing a valid content block index.",
                identity: identity,
                requestID: requestID
            )
        }
        return integer
    }
}

private struct StreamingBlock {
    enum Kind: Equatable {
        case text
        case toolUse
        case thinking
        case redactedThinking
    }

    let kind: Kind
    var isOpen = true
    var text = ""
    var toolCallID: String?
    var toolName: String?
    var initialInput: JSONValue?
    var partialJSON = ""
    var arguments: JSONValue?
    var thinking = ""
    var signature = ""
    var redactedData: String?

    init(
        kind: Kind,
        text: String = "",
        toolCallID: String? = nil,
        toolName: String? = nil,
        initialInput: JSONValue? = nil,
        thinking: String = "",
        signature: String = "",
        redactedData: String? = nil
    ) {
        self.kind = kind
        self.text = text
        self.toolCallID = toolCallID
        self.toolName = toolName
        self.initialInput = initialInput
        self.thinking = thinking
        self.signature = signature
        self.redactedData = redactedData
    }
}
