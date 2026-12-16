import Foundation
import SwiftAgentKit

/// Encodes a portable model request as an Anthropic Messages API HTTP request.
struct AnthropicRequestEncoder: Sendable {
    let configuration: AnthropicConfiguration
    let identity: ModelIdentity
    let capabilities: ModelCapabilities

    /// Builds the HTTP request for one model step.
    ///
    /// - Parameters:
    ///   - request: The validated portable request.
    ///   - stream: Whether to request Server-Sent Events streaming.
    /// - Returns: The fully encoded HTTP request.
    /// - Throws: An `AIError` when configuration, capabilities or request data are invalid,
    ///   or the structured-output schema cannot be expressed in Anthropic's strict dialect.
    func makeHTTPRequest(for request: ModelRequest, stream: Bool) throws -> HTTPRequest {
        try validateConfiguration()
        try validateCapabilities(for: request, stream: stream)
        try validateRequestSettings(request)
        if request.output.isStructured && !request.tools.isEmpty {
            throw AnthropicErrors.unsupported(
                "Combining tools with typed structured output is not supported in v2.0.",
                identity: identity
            )
        }

        let maxTokens = request.maxOutputTokens ?? configuration.maxOutputTokens
        let thinkingBlocks = try AnthropicContinuation.decode(request.continuation, identity: identity)
        if !thinkingBlocks.isEmpty && !request.messages.contains(where: { $0.role == .assistant }) {
            throw AnthropicErrors.configuration(
                "The Anthropic continuation contains signed thinking blocks, but the request has no assistant message to attach them to.",
                identity: identity,
                path: "/messages"
            )
        }
        let lastAssistantIndex = request.messages.lastIndex(where: { $0.role == .assistant })

        var encodedMessages: [JSONValue] = []
        for (index, message) in request.messages.enumerated() {
            let prepended = (index == lastAssistantIndex) ? thinkingBlocks : []
            encodedMessages.append(try encodeMessage(message, index: index, prependedBlocks: prepended))
        }

        var body: [String: JSONValue] = [
            "model": .string(identity.modelID),
            "max_tokens": .number(Double(maxTokens)),
            "messages": .array(encodedMessages),
        ]
        if let instructions = request.instructions, !instructions.isEmpty {
            body["system"] = .string(instructions)
        }
        if let temperature = request.temperature {
            body["temperature"] = .number(temperature)
        }
        if let topP = request.topP {
            body["top_p"] = .number(topP)
        }
        if !request.stopSequences.isEmpty {
            body["stop_sequences"] = .array(request.stopSequences.map { .string($0) })
        }
        if stream {
            body["stream"] = .bool(true)
        }
        if !request.tools.isEmpty {
            body["tools"] = .array(try encodeTools(request.tools))
        }
        if case .structured(_, let schema) = request.output {
            try schema.validateSchema()
            let lowered = try AnthropicSchemaLowering.strictSchema(from: schema, identity: identity)
            body["output_config"] = .object([
                "format": .object([
                    "type": .string("json_schema"),
                    "schema": lowered,
                ]),
            ])
        }

        let url = messagesURL()
        var headers = HTTPHeaders()
        headers["x-api-key"] = configuration.apiKey
        headers["anthropic-version"] = configuration.apiVersion
        headers["content-type"] = "application/json"
        headers["accept"] = stream ? "text/event-stream" : "application/json"
        return HTTPRequest(
            method: "POST",
            url: url,
            headers: headers,
            body: try JSONValue.object(body).encodedData(sortedKeys: true)
        )
    }

    private func validateConfiguration() throws {
        guard !identity.modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnthropicErrors.configuration("Anthropic model ID must not be empty.", identity: identity)
        }
        guard !configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnthropicErrors.configuration("Anthropic API key must not be empty.", identity: identity)
        }
        guard !configuration.apiVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AnthropicErrors.configuration("Anthropic API version must not be empty.", identity: identity)
        }
        guard configuration.maxOutputTokens > 0 else {
            throw AnthropicErrors.configuration("maxOutputTokens must be greater than zero.", identity: identity)
        }
        guard configuration.streamLimits.maxStepBytes > 0 else {
            throw AnthropicErrors.configuration("StreamLimits.maxStepBytes must be greater than zero.", identity: identity)
        }
        guard let scheme = configuration.baseURL.scheme?.lowercased(),
              let host = configuration.baseURL.host?.lowercased(),
              !host.isEmpty
        else {
            throw AnthropicErrors.configuration("Anthropic baseURL must be an absolute HTTP or HTTPS URL.", identity: identity)
        }
        if scheme == "http" {
            let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]
            guard loopbackHosts.contains(host) else {
                throw AnthropicErrors.configuration(
                    "Anthropic baseURL must use HTTPS except for loopback hosts.",
                    identity: identity
                )
            }
        } else if scheme != "https" {
            throw AnthropicErrors.configuration("Anthropic baseURL must use HTTPS.", identity: identity)
        }
    }

    private func validateCapabilities(for request: ModelRequest, stream: Bool) throws {
        if stream && !capabilities.streaming {
            throw AnthropicErrors.unsupported(
                "Model \(identity.modelID) does not support streaming.",
                identity: identity
            )
        }
        if !request.tools.isEmpty && !capabilities.tools {
            throw AnthropicErrors.unsupported(
                "Model \(identity.modelID) does not support tools.",
                identity: identity
            )
        }
        if request.output.isStructured && !capabilities.structuredOutput {
            throw AnthropicErrors.unsupported(
                "Model \(identity.modelID) does not support native structured output.",
                identity: identity
            )
        }
    }

    private func validateRequestSettings(_ request: ModelRequest) throws {
        guard !request.messages.isEmpty else {
            throw AnthropicErrors.configuration("At least one message is required.", identity: identity, path: "/messages")
        }
        if let maxOutputTokens = request.maxOutputTokens, maxOutputTokens <= 0 {
            throw AnthropicErrors.configuration("maxOutputTokens must be greater than zero.", identity: identity, path: "/max_tokens")
        }
        if let temperature = request.temperature {
            guard temperature.isFinite, temperature >= 0, temperature <= 1 else {
                throw AnthropicErrors.configuration("temperature must be between 0 and 1.", identity: identity, path: "/temperature")
            }
        }
        if let topP = request.topP {
            guard topP.isFinite, topP >= 0, topP <= 1 else {
                throw AnthropicErrors.configuration("topP must be between 0 and 1.", identity: identity, path: "/top_p")
            }
        }
        for stop in request.stopSequences where stop.isEmpty {
            throw AnthropicErrors.configuration("stopSequences must not contain empty strings.", identity: identity, path: "/stop_sequences")
        }
    }

    private func encodeMessage(_ message: ModelMessage, index: Int, prependedBlocks: [JSONValue]) throws -> JSONValue {
        let role: String
        switch message.role {
        case .user:
            role = "user"
        case .assistant:
            role = "assistant"
        }
        if message.parts.isEmpty && prependedBlocks.isEmpty {
            throw AnthropicErrors.configuration(
                "Message at index \(index) has no content.",
                identity: identity,
                path: "/messages/\(index)/content"
            )
        }
        var blocks: [JSONValue] = []
        if message.role == .assistant {
            blocks.append(contentsOf: prependedBlocks)
        }
        for (partIndex, part) in message.parts.enumerated() {
            let partPath = "/messages/\(index)/content/\(partIndex)"
            switch part {
            case .text(let text):
                guard !text.isEmpty else {
                    throw AnthropicErrors.configuration("Message text must not be empty.", identity: identity, path: partPath)
                }
                blocks.append(.object([
                    "type": .string("text"),
                    "text": .string(text),
                ]))

            case .toolCall(let call):
                guard message.role == .assistant else {
                    throw AnthropicErrors.configuration(
                        "Tool call parts must appear in an assistant message.",
                        identity: identity,
                        path: partPath
                    )
                }
                guard !call.callID.isEmpty else {
                    throw AnthropicErrors.configuration("Tool call ID must not be empty.", identity: identity, path: partPath)
                }
                guard !call.name.isEmpty else {
                    throw AnthropicErrors.configuration("Tool call name must not be empty.", identity: identity, path: partPath)
                }
                guard case .object = call.arguments else {
                    throw AnthropicErrors.configuration(
                        "Tool call arguments must be a JSON object.",
                        identity: identity,
                        path: partPath + "/arguments"
                    )
                }
                blocks.append(.object([
                    "type": .string("tool_use"),
                    "id": .string(call.callID),
                    "name": .string(call.name),
                    "input": call.arguments,
                ]))

            case .toolResult(let result):
                guard message.role == .user else {
                    throw AnthropicErrors.configuration(
                        "Tool result parts must appear in a user message.",
                        identity: identity,
                        path: partPath
                    )
                }
                guard !result.callID.isEmpty else {
                    throw AnthropicErrors.configuration("Tool result call ID must not be empty.", identity: identity, path: partPath)
                }
                let content: String
                do {
                    content = try result.modelContent()
                } catch {
                    throw AnthropicErrors.context(error, identity: identity)
                }
                var block: [String: JSONValue] = [
                    "type": .string("tool_result"),
                    "tool_use_id": .string(result.callID),
                    "content": .string(content),
                ]
                if result.isError {
                    block["is_error"] = .bool(true)
                }
                blocks.append(.object(block))
            }
        }
        return .object([
            "role": .string(role),
            "content": .array(blocks),
        ])
    }

    private func encodeTools(_ tools: [ToolDescriptor]) throws -> [JSONValue] {
        var seenNames = Set<String>()
        var encoded: [JSONValue] = []
        var strictBudget = AnthropicStrictSchemaBudget()
        var strictToolCount = 0
        for (index, descriptor) in tools.enumerated() {
            guard !descriptor.name.isEmpty else {
                throw AnthropicErrors.configuration("Tool names must not be empty.", identity: identity, path: "/tools/\(index)")
            }
            guard seenNames.insert(descriptor.name).inserted else {
                throw AnthropicErrors.configuration(
                    "Duplicate tool name '\(descriptor.name)'.",
                    identity: identity,
                    path: "/tools/\(index)"
                )
            }
            try descriptor.schema.validateSchema()
            guard case .object = descriptor.schema.underlyingSchema else {
                throw AnthropicErrors.configuration(
                    "Tool '\(descriptor.name)' input schema must be an object.",
                    identity: identity,
                    path: "/tools/\(index)"
                )
            }
            var object: [String: JSONValue] = [
                "name": .string(descriptor.name),
                "description": .string(descriptor.description),
                "input_schema": descriptor.schema.jsonSchema,
            ]
            if configuration.strictTools && strictToolCount < AnthropicStrictSchemaBudget.maxStrictTools {
                var trialBudget = strictBudget
                if let strictSchema = try AnthropicSchemaLowering.strictSchemaIfSupported(
                    from: descriptor.schema,
                    budget: &trialBudget,
                    identity: identity
                ) {
                    object["input_schema"] = strictSchema
                    object["strict"] = .bool(true)
                    strictBudget = trialBudget
                    strictToolCount += 1
                }
            }
            encoded.append(.object(object))
        }
        return encoded
    }

    private func messagesURL() -> URL {
        var url = configuration.baseURL
        let path = url.path
        let normalizedPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        if normalizedPath.hasSuffix("/v1") {
            url.appendPathComponent("messages")
        } else {
            url.appendPathComponent("v1")
            url.appendPathComponent("messages")
        }
        return url
    }
}

/// Validates and decodes the opaque continuation envelope for thinking-block replay.
enum AnthropicContinuation {
    /// Returns the signed thinking blocks stored in a continuation, or an empty array when absent.
    static func decode(_ continuation: ModelContinuation?, identity: ModelIdentity) throws -> [JSONValue] {
        guard let continuation else { return [] }
        guard continuation.matches(identity) else {
            throw AnthropicErrors.configuration(
                "The conversation continuation belongs to \(continuation.providerID)/\(continuation.modelID) and cannot be used with \(identity.providerID)/\(identity.modelID).",
                identity: identity
            )
        }
        guard continuation.formatVersion == 1 else {
            throw AnthropicErrors.unsupported(
                "Anthropic continuation format version \(continuation.formatVersion) is not supported.",
                identity: identity
            )
        }
        guard case .object(let payload) = continuation.payload else {
            throw AnthropicErrors.protocolError(
                "Anthropic continuation payload must be a JSON object.",
                identity: identity,
                path: "/continuation"
            )
        }
        guard let contentValue = payload["assistantContent"] else {
            throw AnthropicErrors.protocolError(
                "Anthropic continuation payload is missing assistantContent.",
                identity: identity,
                path: "/continuation"
            )
        }
        guard case .array(let content) = contentValue else {
            throw AnthropicErrors.protocolError(
                "Anthropic continuation assistantContent must be an array.",
                identity: identity,
                path: "/continuation/assistantContent"
            )
        }
        var blocks: [JSONValue] = []
        for (index, value) in content.enumerated() {
            let path = "/continuation/assistantContent/\(index)"
            guard case .object(let object) = value, let type = object["type"]?.stringValue else {
                throw AnthropicErrors.protocolError(
                    "Anthropic continuation block at index \(index) is malformed.",
                    identity: identity,
                    path: path
                )
            }
            switch type {
            case "thinking":
                guard let thinking = object["thinking"]?.stringValue,
                      let signature = object["signature"]?.stringValue,
                      !signature.isEmpty
                else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic continuation thinking block at index \(index) is malformed.",
                        identity: identity,
                        path: path
                    )
                }
                blocks.append(.object([
                    "type": .string("thinking"),
                    "thinking": .string(thinking),
                    "signature": .string(signature),
                ]))
            case "redacted_thinking":
                guard let data = object["data"]?.stringValue, !data.isEmpty else {
                    throw AnthropicErrors.protocolError(
                        "Anthropic continuation redacted_thinking block at index \(index) is malformed.",
                        identity: identity,
                        path: path
                    )
                }
                blocks.append(.object([
                    "type": .string("redacted_thinking"),
                    "data": .string(data),
                ]))
            default:
                throw AnthropicErrors.protocolError(
                    "Anthropic continuation contains an unsupported block type at index \(index).",
                    identity: identity,
                    path: path
                )
            }
        }
        return blocks
    }

    /// Builds a continuation envelope from signed thinking blocks, or `nil` when there are none.
    static func make(thinkingBlocks: [JSONValue], modelID: String) -> ModelContinuation? {
        guard !thinkingBlocks.isEmpty else { return nil }
        return ModelContinuation(
            formatVersion: 1,
            providerID: AnthropicProvider.providerID,
            modelID: modelID,
            payload: .object([
                "assistantContent": .array(thinkingBlocks),
            ])
        )
    }
}
