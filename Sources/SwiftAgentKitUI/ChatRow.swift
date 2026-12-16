import Foundation
import SwiftAgentKit

/// A user-visible presentation of a failed chat turn.
///
/// The message is safe to display: it comes from the SDK's redacted error summary and never
/// contains raw provider payloads, prompts or credentials.
public struct ChatFailure: Error, Sendable, Hashable, LocalizedError, CustomStringConvertible {
    /// Safe, human-readable summary suitable for display in a chat interface.
    public let message: String
    /// Stable SDK failure category when the failure originated from an `AIError`.
    public let kind: AIError.Kind?

    /// Creates a failure from a display message and an optional SDK failure category.
    public init(message: String, kind: AIError.Kind? = nil) {
        self.message = message
        self.kind = kind
    }

    /// Maps any thrown error into a displayable chat failure.
    ///
    /// `AIError` values use their redacted `message`, so raw provider payloads are never
    /// exposed. Other errors use their localized description when available.
    ///
    /// - Parameter error: The error thrown while producing the chat turn.
    public init(_ error: any Error) {
        if let aiError = error as? AIError {
            self.message = aiError.message
            self.kind = aiError.kind
        } else if let localized = error as? LocalizedError, let description = localized.errorDescription {
            self.message = description
            self.kind = nil
        } else {
            self.message = String(describing: error)
            self.kind = nil
        }
    }

    /// A localized description equal to `message`.
    public var errorDescription: String? {
        message
    }

    /// A textual description equal to `message`.
    public var description: String {
        message
    }
}

/// The lifecycle state of an assistant message row.
public enum AssistantStatus: Sendable, Hashable {
    /// Text is still arriving for this assistant message.
    case streaming
    /// The step or turn completed with the given finish reason.
    case finished(FinishReason)
    /// The caller or user cancelled the turn. Any partial text stays in the row.
    case cancelled
    /// The turn failed. Any partial text stays in the row and the failure is shown separately.
    case failed(ChatFailure)

    /// Whether text may still arrive for this message.
    public var isStreaming: Bool {
        self == .streaming
    }

    /// Whether this message reached a final state.
    public var isTerminal: Bool {
        !isStreaming
    }
}

/// The visible text and lifecycle state of an assistant message.
public struct AssistantMessage: Sendable, Hashable {
    /// Text accumulated so far. After completion this equals the model's authoritative step text.
    public var text: String
    /// Current lifecycle state of the message.
    public var status: AssistantStatus

    /// Creates an assistant message.
    public init(text: String, status: AssistantStatus) {
        self.text = text
        self.status = status
    }
}

/// The lifecycle state of a tool activity row.
///
/// Tool arguments and tool results are deliberately not represented: the presentation model
/// exposes only the tool name and its disposition, never payloads.
public enum ToolActivityStatus: Sendable, Hashable {
    /// The provider started publishing argument fragments; ready to display as in progress.
    case preparingInput
    /// A complete, validated tool call was proposed and is awaiting dispatch or a result.
    case requested
    /// The tool closure completed successfully.
    case succeeded
    /// The tool call failed with a typed, redacted failure. Inputs never reached the closure
    /// for validation or decoding failures.
    case failed(code: ToolFailureCode, message: String)
    /// The call was proposed but not executed because the run stopped or was cancelled.
    case notExecuted

    /// Whether the activity is still waiting for a final disposition.
    public var isPending: Bool {
        self == .preparingInput || self == .requested
    }
}

/// A displayable tool call and its disposition, without arguments or result payloads.
public struct ToolActivity: Identifiable, Sendable, Hashable {
    /// Stable provider tool-call identifier used to correlate status updates.
    public let callID: String
    /// Registered tool name proposed by the model.
    public var name: String
    /// Current disposition of the call.
    public var status: ToolActivityStatus

    /// Stable identifier of the activity, equal to `callID`.
    public var id: String {
        callID
    }

    /// Creates a tool activity row.
    public init(callID: String, name: String, status: ToolActivityStatus = .preparingInput) {
        self.callID = callID
        self.name = name
        self.status = status
    }

    /// Whether the tool call ended in a typed failure.
    public var isFailure: Bool {
        if case .failed = status { return true }
        return false
    }
}

/// One row in the chat presentation model.
///
/// Rows are presentation values, not model history. A row may represent a partial, cancelled
/// or failed assistant turn without adding a fake `ModelMessage` to the committed
/// `Conversation`. Rows receive a stable `id` when created and keep it while streaming.
public struct ChatRow: Identifiable, Sendable, Hashable {
    /// The content of a row.
    public enum Content: Sendable, Hashable {
        /// A message authored by the user.
        case user(String)
        /// An assistant reply, complete, streaming, cancelled or failed.
        case assistant(AssistantMessage)
        /// A tool call requested by the model and its disposition.
        case tool(ToolActivity)
    }

    /// Stable identity that does not change as the row streams or updates.
    public let id: UUID
    /// The row content.
    public var content: Content

    /// Creates a row with a stable identity and content.
    public init(id: UUID = UUID(), content: Content) {
        self.id = id
        self.content = content
    }

    /// Creates a user message row.
    public static func user(_ text: String) -> ChatRow {
        ChatRow(content: .user(text))
    }

    /// Creates an assistant message row.
    public static func assistant(_ text: String, status: AssistantStatus) -> ChatRow {
        ChatRow(content: .assistant(AssistantMessage(text: text, status: status)))
    }

    /// Creates a tool activity row.
    public static func tool(_ activity: ToolActivity) -> ChatRow {
        ChatRow(content: .tool(activity))
    }

    /// Whether the row is a user message.
    public var isUser: Bool {
        if case .user = content { return true }
        return false
    }

    /// Whether the row is an assistant message.
    public var isAssistant: Bool {
        if case .assistant = content { return true }
        return false
    }

    /// Whether the row is a tool activity.
    public var isTool: Bool {
        if case .tool = content { return true }
        return false
    }

    /// The user or assistant text, or `nil` for tool rows.
    public var text: String? {
        switch content {
        case .user(let text):
            return text
        case .assistant(let message):
            return message.text
        case .tool:
            return nil
        }
    }

    /// The assistant message when the row is an assistant row, otherwise `nil`.
    public var assistant: AssistantMessage? {
        if case .assistant(let message) = content { return message }
        return nil
    }

    /// The tool activity when the row is a tool row, otherwise `nil`.
    public var tool: ToolActivity? {
        if case .tool(let activity) = content { return activity }
        return nil
    }
}
