import Foundation
import SwiftAgentKit

/// Accumulates cumulative Anthropic usage fields across streaming events.
struct AnthropicUsageAccumulator: Sendable, Equatable {
    var inputTokens: Int?
    var outputTokens: Int?
    var cacheCreationInputTokens: Int?
    var cacheReadInputTokens: Int?
    var thinkingTokens: Int?

    /// Overwrites fields present in a later cumulative usage payload and keeps omitted fields.
    mutating func merge(_ other: AnthropicUsageAccumulator) {
        if let inputTokens = other.inputTokens { self.inputTokens = inputTokens }
        if let outputTokens = other.outputTokens { self.outputTokens = outputTokens }
        if let cacheCreationInputTokens = other.cacheCreationInputTokens {
            self.cacheCreationInputTokens = cacheCreationInputTokens
        }
        if let cacheReadInputTokens = other.cacheReadInputTokens {
            self.cacheReadInputTokens = cacheReadInputTokens
        }
        if let thinkingTokens = other.thinkingTokens {
            self.thinkingTokens = thinkingTokens
        }
    }

    /// Converts Anthropic's disjoint input counters into portable token usage.
    ///
    /// Anthropic reports total input tokens as input_tokens + cache_creation_input_tokens +
    /// cache_read_input_tokens. The portable inputTokens field is that total so it matches
    /// other providers, and cachedInputTokens is the cache-read portion.
    func tokenUsage() -> TokenUsage {
        var totalInputTokens: Int?
        if let inputTokens {
            totalInputTokens = inputTokens + (cacheCreationInputTokens ?? 0) + (cacheReadInputTokens ?? 0)
        }
        return TokenUsage(
            inputTokens: totalInputTokens,
            outputTokens: outputTokens,
            totalTokens: nil,
            cachedInputTokens: cacheReadInputTokens,
            reasoningTokens: thinkingTokens
        )
    }
}

/// Parses Anthropic usage objects from responses and stream events.
enum AnthropicUsageParser {
    /// Parses one usage object.
    ///
    /// - Parameters:
    ///   - value: The JSON usage object.
    ///   - requireInput: Whether input_tokens must be present.
    ///   - requireOutput: Whether output_tokens must be present.
    ///   - identity: Model identity used for error context.
    ///   - requestID: Provider request identifier used for error context.
    /// - Returns: The parsed accumulator.
    static func parse(
        _ value: JSONValue,
        requireInput: Bool,
        requireOutput: Bool,
        identity: ModelIdentity,
        requestID: String?
    ) throws -> AnthropicUsageAccumulator {
        guard case .object(let object) = value else {
            throw AnthropicErrors.protocolError(
                "Anthropic usage was not a JSON object.",
                identity: identity,
                requestID: requestID,
                path: "/usage"
            )
        }
        var accumulator = AnthropicUsageAccumulator()
        if let input = object["input_tokens"] {
            accumulator.inputTokens = try nonNegativeInt(input, field: "input_tokens", identity: identity, requestID: requestID)
        } else if requireInput {
            throw AnthropicErrors.protocolError(
                "Anthropic usage was missing input_tokens.",
                identity: identity,
                requestID: requestID,
                path: "/usage/input_tokens"
            )
        }
        if let output = object["output_tokens"] {
            accumulator.outputTokens = try nonNegativeInt(output, field: "output_tokens", identity: identity, requestID: requestID)
        } else if requireOutput {
            throw AnthropicErrors.protocolError(
                "Anthropic usage was missing output_tokens.",
                identity: identity,
                requestID: requestID,
                path: "/usage/output_tokens"
            )
        }
        if let cacheCreation = object["cache_creation_input_tokens"] {
            accumulator.cacheCreationInputTokens = try nonNegativeInt(cacheCreation, field: "cache_creation_input_tokens", identity: identity, requestID: requestID)
        }
        if let cacheRead = object["cache_read_input_tokens"] {
            accumulator.cacheReadInputTokens = try nonNegativeInt(cacheRead, field: "cache_read_input_tokens", identity: identity, requestID: requestID)
        }
        if let detailsValue = object["output_tokens_details"] {
            guard case .object(let details) = detailsValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic output_tokens_details was not a JSON object.",
                    identity: identity,
                    requestID: requestID,
                    path: "/usage/output_tokens_details"
                )
            }
            if let thinking = details["thinking_tokens"] {
                accumulator.thinkingTokens = try nonNegativeInt(thinking, field: "thinking_tokens", identity: identity, requestID: requestID)
            }
        }
        return accumulator
    }

    private static func nonNegativeInt(
        _ value: JSONValue,
        field: String,
        identity: ModelIdentity,
        requestID: String?
    ) throws -> Int {
        guard let integer = value.integerValue, integer >= 0 else {
            throw AnthropicErrors.protocolError(
                "Anthropic usage field \(field) was not a non-negative integer.",
                identity: identity,
                requestID: requestID,
                path: "/usage/\(field)"
            )
        }
        return integer
    }
}

/// Maps Anthropic stop reasons to portable finish reasons.
enum AnthropicFinishReason {
    /// Maps one provider stop reason, preserving unrecognized reasons as metadata.
    static func map(_ raw: String) -> FinishReason {
        switch raw {
        case "end_turn", "stop_sequence":
            return .stop
        case "max_tokens", "model_context_window_exceeded":
            return .length
        case "tool_use":
            return .toolCalls
        case "refusal":
            return .refusal
        case "pause_turn":
            return .unknown(raw)
        default:
            return .unknown(raw)
        }
    }
}

/// Decodes a complete non-streaming Anthropic Messages response into a model step.
enum AnthropicResponseDecoder {
    /// Parses a complete JSON response body.
    ///
    /// - Parameters:
    ///   - data: The response body bytes.
    ///   - modelID: Model identifier used for continuation and error context.
    ///   - requestID: Provider request identifier used for error context.
    /// - Returns: The decoded model step.
    /// - Throws: An `AIError` with kind `AIError/Kind/malformedProtocol` when the payload
    ///   violates the Messages response contract.
    static func decode(data: Data, modelID: String, requestID: String?) throws -> ModelStep {
        let identity = ModelIdentity(providerID: AnthropicProvider.providerID, modelID: modelID)
        let root: JSONValue
        do {
            root = try JSONValue(parsing: data)
        } catch {
            throw AnthropicErrors.protocolError(
                "Anthropic response body was not valid JSON.",
                identity: identity,
                requestID: requestID
            )
        }
        guard case .object(let object) = root else {
            throw AnthropicErrors.protocolError(
                "Anthropic response body was not a JSON object.",
                identity: identity,
                requestID: requestID
            )
        }
        guard object["type"]?.stringValue == "message" else {
            throw AnthropicErrors.protocolError(
                "Anthropic response was not a message object.",
                identity: identity,
                requestID: requestID
            )
        }
        guard object["role"]?.stringValue == "assistant" else {
            throw AnthropicErrors.protocolError(
                "Anthropic response did not have the assistant role.",
                identity: identity,
                requestID: requestID
            )
        }
        guard case .array(let content)? = object["content"] else {
            throw AnthropicErrors.protocolError(
                "Anthropic response was missing a content array.",
                identity: identity,
                requestID: requestID,
                path: "/content"
            )
        }

        var parts: [ModelStepPart] = []
        var thinkingBlocks: [JSONValue] = []
        var seenToolCallIDs = Set<String>()
        for (index, blockValue) in content.enumerated() {
            let path = "/content/\(index)"
            guard case .object(let block) = blockValue, let blockType = block["type"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic content block at index \(index) was malformed.",
                    identity: identity,
                    requestID: requestID,
                    path: path
                )
            }
            switch blockType {
            case "text":
                guard let text = block["text"]?.stringValue else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic text block at index \(index) was missing text.",
                        identity: identity,
                        requestID: requestID,
                        path: path + "/text"
                    )
                }
                parts.append(.text(text))

            case "tool_use":
                guard let callID = block["id"]?.stringValue, !callID.isEmpty,
                      let name = block["name"]?.stringValue, !name.isEmpty,
                      let input = block["input"],
                      case .object = input
                else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic tool_use block at index \(index) was malformed.",
                        identity: identity,
                        requestID: requestID,
                        path: path
                    )
                }
                guard seenToolCallIDs.insert(callID).inserted else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic response contained duplicate tool call IDs.",
                        identity: identity,
                        requestID: requestID,
                        path: path + "/id"
                    )
                }
                parts.append(.toolCall(ToolCall(callID: callID, name: name, arguments: input)))

            case "thinking":
                guard let thinking = block["thinking"]?.stringValue,
                      let signature = block["signature"]?.stringValue,
                      !signature.isEmpty
                else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic thinking block at index \(index) was malformed.",
                        identity: identity,
                        requestID: requestID,
                        path: path
                    )
                }
                thinkingBlocks.append(.object([
                    "type": .string("thinking"),
                    "thinking": .string(thinking),
                    "signature": .string(signature),
                ]))

            case "redacted_thinking":
                guard let redacted = block["data"]?.stringValue, !redacted.isEmpty else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic redacted_thinking block at index \(index) was malformed.",
                        identity: identity,
                        requestID: requestID,
                        path: path
                    )
                }
                thinkingBlocks.append(.object([
                    "type": .string("redacted_thinking"),
                    "data": .string(redacted),
                ]))

            default:
                let typeLabel = AnthropicErrors.safeToken(blockType).map { " (\($0))" } ?? ""
                throw AnthropicErrors.protocolError(
                    "Anthropic response contained an unsupported content block type\(typeLabel).",
                    identity: identity,
                    requestID: requestID,
                    path: path
                )
            }
        }

        guard let stopReason = object["stop_reason"]?.stringValue else {
            throw AnthropicErrors.protocolError(
                "Anthropic response was missing stop_reason.",
                identity: identity,
                requestID: requestID,
                path: "/stop_reason"
            )
        }
        let finishReason = AnthropicFinishReason.map(stopReason)
        if finishReason == .toolCalls && !parts.contains(where: { part in
            if case .toolCall = part { return true }
            return false
        }) {
            throw AnthropicErrors.protocolError(
                "Anthropic response stopped for tool use but contained no tool calls.",
                identity: identity,
                requestID: requestID,
                path: "/stop_reason"
            )
        }

        guard let usageValue = object["usage"] else {
            throw AnthropicErrors.protocolError(
                "Anthropic response was missing usage.",
                identity: identity,
                requestID: requestID,
                path: "/usage"
            )
        }
        let usage = try AnthropicUsageParser.parse(
            usageValue,
            requireInput: true,
            requireOutput: true,
            identity: identity,
            requestID: requestID
        ).tokenUsage()

        return ModelStep(
            parts: parts,
            finishReason: finishReason,
            usage: usage,
            continuation: AnthropicContinuation.make(thinkingBlocks: thinkingBlocks, modelID: modelID)
        )
    }
}
