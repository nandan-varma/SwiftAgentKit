#if canImport(SwiftUI)
import SwiftAgentKit
import SwiftUI

/// A minimal, ready-to-embed chat screen backed by a `ChatModel`.
///
/// Own the `ChatModel` in your view with `@State` and pass the model handle to stream against:
///
/// ```swift
/// struct ContentView: View {
///     @State private var chat = ChatModel()
///     let model: any LanguageModel
///
///     var body: some View {
///         ChatView(chat: chat, model: model, instructions: "Answer in one short paragraph.")
///     }
/// }
/// ```
///
/// The view renders user, assistant and tool-activity rows, a separate error banner with a
/// Retry action, and a composer with Send and Stop controls. It cancels the in-flight turn
/// when it disappears. Tool arguments and results are not shown.
@MainActor
public struct ChatView: View {
    @Bindable private var chat: ChatModel
    private let model: any LanguageModel
    private let tools: [Tool]
    private let instructions: String?
    private let runtime: AIRuntime
    @State private var sendTask: Task<Void, Never>?

    /// Creates a chat screen.
    ///
    /// - Parameters:
    ///   - chat: Main-actor chat model owned by the surrounding view.
    ///   - model: Model handle used for each streamed turn.
    ///   - tools: Validated tools available to the bounded tool loop.
    ///   - instructions: Optional system or developer instructions.
    ///   - runtime: Retry, timeout, middleware and telemetry configuration.
    public init(
        chat: ChatModel,
        model: any LanguageModel,
        tools: [Tool] = [],
        instructions: String? = nil,
        runtime: AIRuntime = AIRuntime()
    ) {
        self.chat = chat
        self.model = model
        self.tools = tools
        self.instructions = instructions
        self.runtime = runtime
    }

    /// The chat transcript, error banner and composer.
    public var body: some View {
        VStack(spacing: 0) {
            transcript
            if let error = chat.error {
                errorBanner(error)
            }
            Divider()
            composer
        }
        .onDisappear {
            stop()
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if chat.rows.isEmpty {
                        Text("Start the conversation by sending a message.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 48)
                    }
                    ForEach(chat.rows) { row in
                        ChatRowView(row: row)
                            .id(row.id)
                    }
                }
                .padding()
            }
            .onChange(of: chat.rows.last?.id) { _, newID in
                guard let newID else { return }
                withAnimation {
                    proxy.scrollTo(newID, anchor: .bottom)
                }
            }
            .onChange(of: chat.rows.last?.text) { _, _ in
                guard let lastID = chat.rows.last?.id else { return }
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorBanner(_ error: ChatFailure) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(error.message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if chat.canRetry {
                Button("Retry") {
                    startSend(retry: true)
                }
                .buttonStyle(.bordered)
            }
        }
        .foregroundStyle(.red)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1))
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message", text: $chat.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .disabled(chat.isStreaming)
                .onSubmit {
                    startSend(retry: false)
                }
            if chat.isStreaming {
                Button("Stop") {
                    stop()
                }
            } else {
                Button("Send") {
                    startSend(retry: false)
                }
                .disabled(!chat.canSend)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
    }

    private func startSend(retry: Bool) {
        guard sendTask == nil else { return }
        if retry {
            guard chat.canRetry else { return }
        } else {
            guard chat.canSend else { return }
        }
        sendTask = Task {
            if retry {
                await chat.retry(
                    using: model,
                    tools: tools,
                    instructions: instructions,
                    runtime: runtime
                )
            } else {
                await chat.send(
                    using: model,
                    tools: tools,
                    instructions: instructions,
                    runtime: runtime
                )
            }
            sendTask = nil
        }
    }

    private func stop() {
        chat.stop()
        sendTask?.cancel()
        sendTask = nil
    }
}

/// Renders one `ChatRow` as a bubble, tool activity line or status message.
struct ChatRowView: View {
    let row: ChatRow

    var body: some View {
        switch row.content {
        case .user(let text):
            HStack {
                Spacer(minLength: 40)
                Text(text)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12))
            }
        case .assistant(let message):
            assistantView(message)
        case .tool(let activity):
            toolView(activity)
        }
    }

    private func assistantView(_ message: AssistantMessage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !message.text.isEmpty {
                Text(message.text)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            }
            switch message.status {
            case .streaming:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Streaming…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .finished(let reason):
                if message.text.isEmpty || reason != .stop {
                    Text(finishLabel(reason))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .cancelled:
                Text(message.text.isEmpty ? "Cancelled" : "Stopped — partial reply kept")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let failure):
                Text(message.text.isEmpty ? "Failed: \(failure.message)" : "Partial reply — failed: \(failure.message)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toolView(_ activity: ToolActivity) -> some View {
        HStack(spacing: 6) {
            Image(systemName: toolSymbol(activity.status))
                .foregroundStyle(activity.isFailure ? Color.red : Color.secondary)
            Text(activity.name)
                .font(.caption.monospaced())
            Text(toolLabel(activity.status))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toolSymbol(_ status: ToolActivityStatus) -> String {
        switch status {
        case .preparingInput, .requested:
            return "hammer"
        case .succeeded:
            return "checkmark.circle"
        case .failed:
            return "xmark.octagon"
        case .notExecuted:
            return "minus.circle"
        }
    }

    private func toolLabel(_ status: ToolActivityStatus) -> String {
        switch status {
        case .preparingInput:
            return "receiving arguments"
        case .requested:
            return "requested"
        case .succeeded:
            return "completed"
        case .failed(let code, let message):
            return "failed (\(code.rawValue)): \(message)"
        case .notExecuted:
            return "not executed"
        }
    }

    private func finishLabel(_ reason: FinishReason) -> String {
        switch reason {
        case .stop:
            return "Completed"
        case .length:
            return "Stopped at the output limit"
        case .toolCalls:
            return "Requested tools"
        case .contentFilter:
            return "Stopped by a content filter"
        case .refusal:
            return "The model refused to answer"
        case .stepLimit:
            return "Stopped at the step limit"
        case .toolLimit:
            return "Stopped at the tool limit"
        case .stopCondition:
            return "Stopped by a stop condition"
        case .unknown(let raw):
            return "Stopped (\(raw))"
        }
    }
}
#endif
