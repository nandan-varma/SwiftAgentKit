#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit

/// The validated inputs for one native Foundation Models session invocation.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
struct AppleRequestPlan: Sendable {
    let transcript: Transcript
    let promptText: String
    let options: GenerationOptions
    let structuredSchema: GenerationSchema?
    let portableSchema: Schema?

    /// Validates the final generated value against the portable schema before it is returned.
    static func validate(
        _ value: JSONValue,
        portableSchema: Schema?,
        identity: ModelIdentity
    ) throws {
        guard let portableSchema else { return }
        do {
            let issues = try portableSchema.validate(value)
            guard let first = issues.first else { return }
            throw AIError(
                kind: .schema,
                message: "Apple Foundation Models guided output did not satisfy the schema.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: first.pointer,
                issues: issues
            )
        } catch let error as AIError {
            throw error.withContext(identity)
        }
    }
}

/// Builds native transcripts, prompts, generation options and guided schemas from ModelRequest.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum AppleRequestPlanner {
    /// Validates a portable request and prepares it for Foundation Models.
    ///
    /// Unsupported request options, portable tool-result or non-text parts and continuation
    /// envelopes fail before any session is created. Tool descriptors are allowed because
    /// AppleFoundationModel bridges registered SDK tools to Foundation Models' native tools.
    /// The final message must be a user prompt.
    static func makePlan(_ request: ModelRequest, identity: ModelIdentity) throws -> AppleRequestPlan {
        if request.continuation != nil {
            throw AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models replays portable text history and does not accept continuation envelopes.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "continuation"
            )
        }
        if request.output.isStructured && !request.tools.isEmpty {
            throw AIError(
                kind: .unsupportedCapability,
                message: "Combining tools with typed structured output is not supported in v2.0.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "tools"
            )
        }
        if request.topP != nil {
            throw AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support top-p sampling (topP).",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "topP"
            )
        }
        if !request.stopSequences.isEmpty {
            throw AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support stop sequences (stopSequences).",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "stopSequences"
            )
        }
        if let temperature = request.temperature, !temperature.isFinite {
            throw AIError(
                kind: .configuration,
                message: "temperature must be finite.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "temperature"
            )
        }
        if let maxOutputTokens = request.maxOutputTokens, maxOutputTokens <= 0 {
            throw AIError(
                kind: .configuration,
                message: "maxOutputTokens must be greater than zero.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "maxOutputTokens"
            )
        }
        let history = try makePromptHistory(messages: request.messages, identity: identity)
        var entries: [Transcript.Entry] = []
        if let instructions = request.instructions, !instructions.isEmpty {
            let segment = Transcript.Segment.text(Transcript.TextSegment(content: instructions))
            entries.append(.instructions(Transcript.Instructions(segments: [segment], toolDefinitions: [])))
        }
        entries.append(contentsOf: history.history)
        let transcript = Transcript(entries: entries)

        #if compiler(>=6.4)
        let options = GenerationOptions(
            temperature: request.temperature,
            maximumResponseTokens: request.maxOutputTokens
        )
        #else
        let options = GenerationOptions(
            sampling: nil,
            temperature: request.temperature,
            maximumResponseTokens: request.maxOutputTokens
        )
        #endif

        let structuredSchema: GenerationSchema?
        let portableSchema: Schema?
        switch request.output {
        case .text:
            structuredSchema = nil
            portableSchema = nil
        case .structured(let name, let schema):
            structuredSchema = try FoundationModelSchemaLowering.lower(schema, name: name, identity: identity)
            portableSchema = schema
        }
        return AppleRequestPlan(
            transcript: transcript,
            promptText: history.promptText,
            options: options,
            structuredSchema: structuredSchema,
            portableSchema: portableSchema
        )
    }

    /// Converts portable text messages into a Transcript history and a final prompt.
    ///
    /// - Parameters:
    ///   - messages: Portable messages in order. The last message must be a user prompt.
    ///   - identity: Model identity added to errors.
    /// - Returns: History entries excluding the final user prompt plus its text.
    /// - Throws: AIError for empty messages, tool-call or tool-result parts, non-text-only
    ///   messages, or a final message that is not a user prompt.
    static func makePromptHistory(
        messages: [ModelMessage],
        identity: ModelIdentity
    ) throws -> (history: [Transcript.Entry], promptText: String) {
        guard !messages.isEmpty else {
            throw AIError(
                kind: .configuration,
                message: "A request must contain at least one message.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "messages"
            )
        }
        var entries: [Transcript.Entry] = []
        var lastTexts: [String] = []
        for (messageIndex, message) in messages.enumerated() {
            var segments: [Transcript.Segment] = []
            var texts: [String] = []
            for (partIndex, part) in message.parts.enumerated() {
                switch part {
                case .text(let value):
                    texts.append(value)
                    segments.append(.text(Transcript.TextSegment(content: value)))
                case .toolCall:
                    throw AIError(
                        kind: .unsupportedCapability,
                        message: "Apple Foundation Models runs tools inside its session and cannot replay portable tool-call history.",
                        providerID: identity.providerID,
                        modelID: identity.modelID,
                        path: "/messages/\(messageIndex)/parts/\(partIndex)"
                    )
                case .toolResult:
                    throw AIError(
                        kind: .unsupportedCapability,
                        message: "Apple Foundation Models runs tools inside its session and cannot replay portable tool-result history.",
                        providerID: identity.providerID,
                        modelID: identity.modelID,
                        path: "/messages/\(messageIndex)/parts/\(partIndex)"
                    )
                }
            }
            guard !segments.isEmpty else {
                throw AIError(
                    kind: .configuration,
                    message: "Message at index \(messageIndex) contains no content parts.",
                    providerID: identity.providerID,
                    modelID: identity.modelID,
                    path: "/messages/\(messageIndex)"
                )
            }
            switch message.role {
            case .user:
                entries.append(.prompt(Transcript.Prompt(segments: segments)))
            case .assistant:
                entries.append(.response(Transcript.Response(assetIDs: [], segments: segments)))
            }
            if messageIndex == messages.count - 1 {
                lastTexts = texts
            }
        }
        guard messages.last?.role == .user else {
            throw AIError(
                kind: .configuration,
                message: "Apple Foundation Models requires the final message to be a user prompt.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                path: "/messages/\(messages.count - 1)/role"
            )
        }
        entries.removeLast()
        return (entries, lastTexts.joined())
    }
}
#endif
