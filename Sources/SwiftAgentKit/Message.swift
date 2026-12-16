import Foundation

/// A tool call proposed by a model or stored in conversation history.
public struct ToolCall: Sendable, Hashable, Codable {
    /// Stable provider tool-call identifier used to correlate results.
    public let callID: String
    /// Registered tool name.
    public let name: String
    /// Complete parsed JSON arguments. Partial fragments never become a ``ToolCall``.
    public let arguments: JSONValue

    /// Creates a complete tool call proposal.
    public init(callID: String, name: String, arguments: JSONValue) {
        self.callID = callID
        self.name = name
        self.arguments = arguments
    }
}

/// A complete argument fragment notification for a tool call the provider is streaming.
public struct ToolInputStarted: Sendable, Hashable, Codable {
    /// Stable tool-call identifier the fragments belong to.
    public let callID: String
    /// Tool name announced by the provider.
    public let name: String

    /// Creates a tool-input start notification.
    public init(callID: String, name: String) {
        self.callID = callID
        self.name = name
    }
}

/// One incremental fragment of tool-call argument JSON.
public struct ToolInputDelta: Sendable, Hashable, Codable {
    /// Stable tool-call identifier the fragment belongs to.
    public let callID: String
    /// Raw argument JSON fragment. Fragments are never executed.
    public let delta: String

    /// Creates a tool-input delta notification.
    public init(callID: String, delta: String) {
        self.callID = callID
        self.delta = delta
    }
}

/// The role of a portable model message.
public enum MessageRole: String, Sendable, Hashable, Codable {
    /// Content authored by the user or returned to the model as tool results.
    case user
    /// Content produced by the assistant, including tool calls.
    case assistant
}

/// An ordered part of a portable ``ModelMessage``.
public enum ContentPart: Sendable, Hashable, Codable {
    /// Plain text content.
    case text(String)
    /// A complete assistant tool-call proposal.
    case toolCall(ToolCall)
    /// A tool result returned to the model for a prior proposal.
    case toolResult(ToolResult)
}

/// A portable conversation message: a role plus ordered content parts.
///
/// Instructions are passed separately on requests rather than stored inside messages.
public struct ModelMessage: Sendable, Hashable, Codable {
    /// Who authored the message.
    public var role: MessageRole
    /// Ordered text, tool-call and tool-result parts.
    public var parts: [ContentPart]

    /// Creates a message with an explicit role and ordered parts.
    public init(role: MessageRole, parts: [ContentPart]) {
        self.role = role
        self.parts = parts
    }

    /// Creates a user message containing one text part.
    public static func user(_ text: String) -> ModelMessage {
        ModelMessage(role: .user, parts: [.text(text)])
    }

    /// Creates an assistant message containing one text part.
    public static func assistant(_ text: String) -> ModelMessage {
        ModelMessage(role: .assistant, parts: [.text(text)])
    }

    /// Creates a user message with explicit ordered parts.
    public static func user(parts: [ContentPart]) -> ModelMessage {
        ModelMessage(role: .user, parts: parts)
    }

    /// Creates an assistant message with explicit ordered parts.
    public static func assistant(parts: [ContentPart]) -> ModelMessage {
        ModelMessage(role: .assistant, parts: parts)
    }

    /// Creates an assistant message containing only tool-call proposals.
    public static func assistant(toolCalls: [ToolCall]) -> ModelMessage {
        ModelMessage(role: .assistant, parts: toolCalls.map { .toolCall($0) })
    }

    /// Creates a user message containing ordered tool results.
    public static func user(toolResults: [ToolResult]) -> ModelMessage {
        ModelMessage(role: .user, parts: toolResults.map { .toolResult($0) })
    }

    /// All text parts concatenated in order.
    public var text: String {
        var result = ""
        for part in parts {
            if case .text(let value) = part {
                result += value
            }
        }
        return result
    }
}

/// An opaque, versioned provider continuation envelope attached to a ``Conversation``.
///
/// The payload can contain sensitive provider state. Its default descriptions intentionally
/// omit the payload so it is not accidentally logged or shown in UI.
public struct ModelContinuation: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Version of the envelope layout.
    public let formatVersion: Int
    /// Provider that produced the envelope.
    public let providerID: String
    /// Model that produced the envelope.
    public let modelID: String
    /// Opaque provider payload required for lossless same-model replay.
    public let payload: JSONValue

    /// Creates an opaque provider continuation envelope.
    public init(formatVersion: Int = 1, providerID: String, modelID: String, payload: JSONValue) {
        self.formatVersion = formatVersion
        self.providerID = providerID
        self.modelID = modelID
        self.payload = payload
    }

    /// Whether this envelope belongs to the given model identity.
    public func matches(_ identity: ModelIdentity) -> Bool {
        providerID == identity.providerID && modelID == identity.modelID
    }

    /// A redacted description that omits the opaque payload.
    public var description: String {
        "ModelContinuation(version: \(formatVersion), providerID: \(providerID), modelID: \(modelID))"
    }

    /// A redacted debug description that omits the opaque payload.
    public var debugDescription: String {
        description
    }
}

/// Portable conversation history plus an optional same-provider continuation envelope.
///
/// The SDK never mutates or persists an application's conversation; operations return new
/// values. Use ``portable`` to intentionally drop provider continuity when switching providers.
public struct Conversation: Sendable, Hashable, Codable {
    /// Ordered portable messages.
    public var messages: [ModelMessage]
    /// Opaque continuation for lossless replay with the same provider and model.
    public var continuation: ModelContinuation?

    /// Creates a conversation from portable messages and an optional continuation envelope.
    public init(messages: [ModelMessage] = [], continuation: ModelContinuation? = nil) {
        self.messages = messages
        self.continuation = continuation
    }

    /// Returns a copy with one message appended.
    public func appending(_ message: ModelMessage) -> Conversation {
        Conversation(messages: messages + [message], continuation: continuation)
    }

    /// Returns a copy with messages appended in order.
    public func appending(contentsOf newMessages: [ModelMessage]) -> Conversation {
        Conversation(messages: messages + newMessages, continuation: continuation)
    }

    /// Appends a message in place.
    public mutating func append(_ message: ModelMessage) {
        messages.append(message)
    }

    /// A copy containing only portable messages and no provider continuation envelope.
    ///
    /// Use this when switching providers or exporting history for storage elsewhere.
    public var portable: Conversation {
        Conversation(messages: messages, continuation: nil)
    }
}

extension Conversation: CustomStringConvertible, CustomDebugStringConvertible {
    /// A redacted summary that omits message contents and opaque continuation payloads.
    public var description: String {
        let continuationDescription = continuation.map { $0.description } ?? "nil"
        return "Conversation(messages: \(messages.count), continuation: \(continuationDescription))"
    }

    /// A redacted debug description equal to ``description``.
    public var debugDescription: String {
        description
    }
}