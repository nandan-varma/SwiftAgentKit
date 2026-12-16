import Foundation
import Observation
import SwiftAgentKit

/// A main-actor, observable presentation model for a streaming chat screen.
///
/// `ChatModel` consumes the SDK's normalized `StreamEvent` sequence and projects it into
/// `rows` that SwiftUI views can render directly. Rows are presentation state rather than
/// model history: a row can show a partial, cancelled or failed assistant reply without
/// adding a fake `ModelMessage` to the committed `conversation`.
///
/// Use it from a view that owns the model in `@State`:
///
/// ```swift
/// struct ChatScreen: View {
///     @State private var chat = ChatModel()
///     let model: any LanguageModel
///
///     var body: some View {
///         ChatView(chat: chat, model: model)
///     }
/// }
/// ```
///
/// Keep `ChatModel` on the main actor and run `send(using:tools:instructions:stopWhen:runtime:)`
/// from a view-owned task. Call `stop()` or cancel that task to end a turn; the partial reply
/// stays visible with `AssistantStatus/cancelled` and the committed conversation is unchanged.
///
/// Text deltas are coalesced into at most one row mutation per `renderInterval` while a reply
/// streams, so fast providers do not cause a render per token. No delta is dropped: pending
/// text is always flushed before any other event and before the turn ends.
@MainActor
@Observable
public final class ChatModel {
    /// Ordered presentation rows for the current transcript.
    ///
    /// Row identities are stable from creation through streaming updates, so views can use
    /// `ChatRow/id` directly with `ForEach` and `ScrollViewReader`.
    public private(set) var rows: [ChatRow] = []

    /// Text bound to the chat composer.
    ///
    /// `send(using:tools:instructions:stopWhen:runtime:)` sends this text and clears the draft
    /// once the turn starts. Whitespace-only drafts are ignored.
    public var draft: String = ""

    /// Whether a streamed turn is currently in flight.
    public private(set) var isStreaming = false

    /// The most recent user-visible failure, or `nil` when the last turn succeeded or is running.
    ///
    /// Render this separately from `draft` and from any partial assistant text.
    public private(set) var error: ChatFailure?

    /// The last committed conversation, suitable for passing to the next turn or persisting.
    ///
    /// The conversation only advances when a stream emits its successful `.finish` event.
    /// Failed and cancelled turns leave `conversation` at the previous committed state, so
    /// `retry(using:tools:instructions:stopWhen:runtime:)` can resend the last prompt without
    /// duplicating history.
    public private(set) var conversation: Conversation

    /// Minimum interval between row mutations while text deltas stream in.
    ///
    /// Use `.zero` to apply every delta immediately. Coalescing never drops text: pending
    /// deltas are flushed when a non-delta event arrives and when the turn ends.
    public let renderInterval: Duration

    /// The last user prompt that was attempted, used by `retry(using:tools:instructions:stopWhen:runtime:)`.
    private var lastPrompt: String?

    /// Whether the last attempted turn ended in failure or cancellation.
    private var lastTurnFailed = false

    private let clock = ContinuousClock()

    @ObservationIgnored private var activeStream: TextStream?
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var lastFlush: ContinuousClock.Instant
    @ObservationIgnored private var currentAssistantRowID: UUID?
    @ObservationIgnored private var toolRowIDs: [String: UUID] = [:]

    /// Creates a chat model.
    ///
    /// - Parameters:
    ///   - conversation: Initial committed conversation. Pass empty history for a new chat or a
    ///     previously saved `Conversation` to continue it.
    ///   - renderInterval: Minimum interval between text row updates while streaming. Defaults
    ///     to 33 milliseconds (about 30 frames per second). Pass `.zero` to disable coalescing.
    public init(conversation: Conversation = Conversation(), renderInterval: Duration = .milliseconds(33)) {
        self.conversation = conversation
        self.renderInterval = max(renderInterval, .zero)
        self.lastFlush = ContinuousClock().now
    }

    /// Whether `draft` contains non-whitespace text and no turn is streaming.
    public var canSend: Bool {
        !isStreaming && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the last turn failed or was cancelled and can be retried.
    ///
    /// Retrying removes the failed or cancelled rows after the last user row and resends that
    /// user prompt against the last committed `conversation`.
    public var canRetry: Bool {
        !isStreaming && lastPrompt != nil && lastTurnFailed
    }

    /// Sends the current `draft` as a new user turn and streams the reply into `rows`.
    ///
    /// Does nothing when a turn is already streaming or when `draft` is blank. Errors do not
    /// throw: they are recorded in `error` and on the affected assistant row (`AssistantStatus/failed(_:)`).
    ///
    /// - Parameters:
    ///   - model: Model handle used to stream the turn.
    ///   - tools: Validated tools available to the bounded tool loop. Tool events appear as
    ///     `ChatRow/Content/tool(_:)` rows without arguments or result payloads.
    ///   - instructions: Optional system or developer instructions.
    ///   - stopWhen: Optional stop conditions tightening the default step and tool budget.
    ///   - runtime: Retry, timeout, middleware and telemetry configuration.
    public func send(
        using model: any LanguageModel,
        tools: [Tool] = [],
        instructions: String? = nil,
        stopWhen: StopCondition? = nil,
        runtime: AIRuntime = AIRuntime()
    ) async {
        guard !isStreaming else { return }
        let text = draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = ""
        await streamTurn(
            userText: text,
            removingRowsFrom: nil,
            appendingUserRow: true,
            model: model,
            tools: tools,
            instructions: instructions,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Sends an explicit user message and streams the reply into `rows`.
    ///
    /// Assigns `text` to `draft` and calls `send(using:tools:instructions:stopWhen:runtime:)`, so
    /// the draft is cleared when the turn starts and left untouched when a turn is already
    /// streaming or `text` is blank.
    ///
    /// - Parameters:
    ///   - text: User message to send.
    ///   - model: Model handle used to stream the turn.
    ///   - tools: Validated tools available to the bounded tool loop.
    ///   - instructions: Optional system or developer instructions.
    ///   - stopWhen: Optional stop conditions tightening the default step and tool budget.
    ///   - runtime: Retry, timeout, middleware and telemetry configuration.
    public func send(
        _ text: String,
        using model: any LanguageModel,
        tools: [Tool] = [],
        instructions: String? = nil,
        stopWhen: StopCondition? = nil,
        runtime: AIRuntime = AIRuntime()
    ) async {
        guard !isStreaming else { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = text
        await send(using: model, tools: tools, instructions: instructions, stopWhen: stopWhen, runtime: runtime)
    }

    /// Retries the last failed or cancelled turn.
    ///
    /// Removes the failed or cancelled assistant and tool rows after the last user row, then
    /// streams that same user prompt again against the last committed `conversation`. Does
    /// nothing unless `canRetry` is `true`.
    ///
    /// - Parameters:
    ///   - model: Model handle used to stream the retried turn.
    ///   - tools: Validated tools available to the bounded tool loop.
    ///   - instructions: Optional system or developer instructions.
    ///   - stopWhen: Optional stop conditions tightening the default step and tool budget.
    ///   - runtime: Retry, timeout, middleware and telemetry configuration.
    public func retry(
        using model: any LanguageModel,
        tools: [Tool] = [],
        instructions: String? = nil,
        stopWhen: StopCondition? = nil,
        runtime: AIRuntime = AIRuntime()
    ) async {
        guard canRetry, let prompt = lastPrompt else { return }
        let removeFrom = rows.lastIndex(where: \.isUser).map { $0 + 1 } ?? rows.count
        await streamTurn(
            userText: prompt,
            removingRowsFrom: removeFrom,
            appendingUserRow: false,
            model: model,
            tools: tools,
            instructions: instructions,
            stopWhen: stopWhen,
            runtime: runtime
        )
    }

    /// Cancels the in-flight turn, if any.
    ///
    /// Cancellation surfaces as `CancellationError` from the stream, so the partial assistant
    /// text stays in its row with `AssistantStatus/cancelled`, unresolved tools become
    /// `ToolActivityStatus/notExecuted`, and `conversation` is not advanced.
    public func stop() {
        activeStream?.cancel()
    }

    /// Resets the transcript, committed conversation, failure and draft.
    ///
    /// Does nothing while a turn is streaming; call `stop()` first.
    public func clear() {
        guard !isStreaming else { return }
        rows.removeAll()
        conversation = Conversation()
        error = nil
        lastPrompt = nil
        lastTurnFailed = false
        draft = ""
    }

    // MARK: - Turn lifecycle

    private func streamTurn(
        userText: String,
        removingRowsFrom cut: Int?,
        appendingUserRow: Bool,
        model: any LanguageModel,
        tools: [Tool],
        instructions: String?,
        stopWhen: StopCondition?,
        runtime: AIRuntime
    ) async {
        error = nil
        lastPrompt = userText
        lastTurnFailed = false
        if let cut, cut < rows.count {
            rows.removeSubrange(cut...)
        }
        if appendingUserRow {
            rows.append(ChatRow(content: .user(userText)))
        }
        isStreaming = true
        pendingText = ""
        currentAssistantRowID = nil
        toolRowIDs.removeAll()
        flushTask?.cancel()
        flushTask = nil

        let stream = streamText(
            model: model,
            conversation: conversation.appending(.user(userText)),
            instructions: instructions,
            tools: tools,
            stopWhen: stopWhen,
            runtime: runtime
        )
        activeStream = stream

        var didFinish = false
        do {
            for try await event in stream {
                if handle(event) {
                    didFinish = true
                }
            }
            finishRendering()
            if !didFinish {
                let failure = ChatFailure(
                    message: "The stream ended without a result.",
                    kind: .malformedProtocol
                )
                applyFailure(failure)
            }
        } catch is CancellationError {
            finishRendering()
            applyCancellation()
        } catch {
            finishRendering()
            if !didFinish {
                applyFailure(ChatFailure(error))
            }
        }

        stream.cancel()
        flushTask?.cancel()
        flushTask = nil
        activeStream = nil
        isStreaming = false
    }

    /// Applies one stream event to the presentation rows. Returns `true` for `.finish`.
    private func handle(_ event: StreamEvent<String>) -> Bool {
        switch event {
        case .stepStarted:
            flushPendingTextNow()
            currentAssistantRowID = nil
            return false

        case .textDelta(let delta):
            ensureAssistantRow()
            pendingText += delta
            scheduleFlush()
            return false

        case .textSnapshot(let text):
            let id = ensureAssistantRow()
            cancelScheduledFlush()
            pendingText = ""
            updateAssistantRow(id) { message in
                message.text = text
            }
            lastFlush = clock.now
            return false

        case .toolInputStarted(let started):
            flushPendingTextNow()
            upsertToolRow(callID: started.callID, name: started.name, status: .preparingInput)
            return false

        case .toolInputDelta:
            flushPendingTextNow()
            return false

        case .toolCall(let call):
            flushPendingTextNow()
            upsertToolRow(callID: call.callID, name: call.name, status: .requested)
            return false

        case .toolResult(let result):
            flushPendingTextNow()
            let status: ToolActivityStatus
            switch result.outcome {
            case .success:
                status = .succeeded
            case .failure(let failure):
                status = .failed(code: failure.code, message: failure.message)
            }
            upsertToolRow(callID: result.callID, name: result.toolName, status: status)
            return false

        case .stepFinished(let step):
            flushPendingTextNow()
            finalizeAssistantRow(for: step)
            return false

        case .partial:
            flushPendingTextNow()
            return false

        case .finish(let result):
            let id = ensureAssistantRow()
            cancelScheduledFlush()
            pendingText = ""
            updateAssistantRow(id) { message in
                message.text = result.text
                message.status = .finished(result.finishReason)
            }
            markUnresolvedToolsNotExecuted()
            conversation = result.conversation
            error = nil
            lastTurnFailed = false
            return true
        }
    }

    // MARK: - Assistant rows

    @discardableResult
    private func ensureAssistantRow() -> UUID {
        if let id = currentAssistantRowID, rows.contains(where: { $0.id == id }) {
            return id
        }
        let row = ChatRow(content: .assistant(AssistantMessage(text: "", status: .streaming)))
        rows.append(row)
        currentAssistantRowID = row.id
        return row.id
    }

    private func updateAssistantRow(_ id: UUID, _ mutate: (inout AssistantMessage) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        guard case .assistant(var message) = rows[index].content else { return }
        mutate(&message)
        rows[index].content = .assistant(message)
    }

    private func finalizeAssistantRow(for step: StepResult) {
        if currentAssistantRowID == nil && step.text.isEmpty {
            return
        }
        let id = ensureAssistantRow()
        updateAssistantRow(id) { message in
            message.text = step.text
            message.status = .finished(step.finishReason)
        }
    }

    // MARK: - Tool rows

    private func upsertToolRow(callID: String, name: String, status: ToolActivityStatus) {
        if let id = toolRowIDs[callID], let index = rows.firstIndex(where: { $0.id == id }) {
            guard case .tool(var activity) = rows[index].content else { return }
            activity.name = name
            activity.status = status
            rows[index].content = .tool(activity)
            return
        }
        let activity = ToolActivity(callID: callID, name: name, status: status)
        let row = ChatRow(content: .tool(activity))
        rows.append(row)
        toolRowIDs[callID] = row.id
    }

    private func markUnresolvedToolsNotExecuted() {
        for index in rows.indices {
            guard case .tool(var activity) = rows[index].content, activity.status.isPending else { continue }
            activity.status = .notExecuted
            rows[index].content = .tool(activity)
        }
    }

    // MARK: - Text coalescing

    private func scheduleFlush() {
        if renderInterval <= .zero {
            flushPendingTextNow()
            lastFlush = clock.now
            return
        }
        if clock.now - lastFlush >= renderInterval {
            flushPendingTextNow()
            lastFlush = clock.now
            return
        }
        guard flushTask == nil else { return }
        let interval = renderInterval
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.flushScheduledText()
        }
    }

    private func flushScheduledText() {
        flushTask = nil
        flushPendingTextNow()
        lastFlush = clock.now
    }

    private func cancelScheduledFlush() {
        flushTask?.cancel()
        flushTask = nil
    }

    private func flushPendingTextNow() {
        guard !pendingText.isEmpty else { return }
        let delta = pendingText
        pendingText = ""
        guard let id = currentAssistantRowID else { return }
        updateAssistantRow(id) { message in
            message.text += delta
        }
    }

    private func finishRendering() {
        cancelScheduledFlush()
        flushPendingTextNow()
    }

    // MARK: - Terminal states

    private func applyCancellation() {
        markUnresolvedToolsNotExecuted()
        let id = ensureAssistantRow()
        updateAssistantRow(id) { message in
            message.status = .cancelled
        }
        lastTurnFailed = true
    }

    private func applyFailure(_ failure: ChatFailure) {
        markUnresolvedToolsNotExecuted()
        let id = ensureAssistantRow()
        updateAssistantRow(id) { message in
            message.status = .failed(failure)
        }
        error = failure
        lastTurnFailed = true
    }
}
