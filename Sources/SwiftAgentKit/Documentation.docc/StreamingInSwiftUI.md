# Streaming in SwiftUI

`SwiftAgentKitUI` ships a small, observable chat presentation model and a minimal chat view.
Keep your own view state in `@State`, bind a view-owned task to sending, and cancel on Stop or
disappearance.

## Show the ready-made chat view

```swift
import SwiftAgentKit
import SwiftAgentKitOpenAI
import SwiftAgentKitUI
import SwiftUI

struct ContentView: View {
    @State private var chat = ChatModel()
    private let model: any LanguageModel

    init() {
        let openAI = OpenAIProvider(apiKey: serverAPIKey)
        self.model = openAI.responses("gpt-4.1")
    }

    var body: some View {
        ChatView(
            chat: chat,
            model: model,
            instructions: "Answer in two short sentences."
        )
    }
}
```

`ChatView` renders user, assistant and tool-activity rows, a separate error banner with a
Retry action, and a composer with Send and Stop buttons. It cancels the in-flight turn when it
disappears. Pass `tools:` to make the chat a bounded tool loop.

## Presentation rows are not model history

`ChatModel` projects normalized ``StreamEvent`` values into `rows` of `ChatRow`:

- `.user(text)` for user messages.
- `.assistant(AssistantMessage)` with text and an `AssistantStatus`: `.streaming`,
  `.finished(FinishReason)`, `.cancelled` or `.failed(ChatFailure)`.
- `.tool(ToolActivity)` with only the tool name and a `ToolActivityStatus`:
  `.preparingInput`, `.requested`, `.succeeded`, `.failed(code:message:)` or `.notExecuted`.

Rows are presentation state, not ``ModelMessage`` values. A partial, cancelled or failed
assistant reply stays visible in its row without adding a fake model message to the
committed `conversation`. Tool arguments and results are never exposed in rows by default.

Each row receives a stable `id` when created and keeps it while streaming, so `ForEach` and
`ScrollViewReader` work without flicker.

## Send, cancel and retry

```swift
let chat = ChatModel()

// Send the current draft; errors are recorded in chat.error instead of thrown.
await chat.send(using: model, instructions: "Be concise.")

// Or send an explicit message.
await chat.send("What is new in Swift?", using: model)

// Cancel the in-flight turn from a Stop button or on disappear.
chat.stop()

// After a failure or cancellation, remove the failed rows and resend the last prompt.
if chat.canRetry {
    await chat.retry(using: model, instructions: "Be concise.")
}
```

The committed `conversation` only advances when a stream emits its successful `.finish`
event. Cancelled and failed turns keep their partial text in the row and leave
`conversation` unchanged, so `retry(using:tools:instructions:stopWhen:runtime:)` resends the last
user prompt without duplicating history. A turn stopped by a caller-supplied stop condition
or budget still finishes with a result and is committed. Calling `clear()` resets rows,
conversation, failure and draft while no turn is running.

Errors are reported separately from the draft and the partial reply: `chat.error` holds a
`ChatFailure` with a safe message and the stable `AIError.Kind` when the failure came from
the SDK.

## Write your own view

`ChatModel` is a plain `@MainActor @Observable` class, so any SwiftUI layout can consume it:

```swift
struct TranscriptView: View {
    @Bindable var chat: ChatModel
    let model: any LanguageModel
    @State private var sendTask: Task<Void, Never>?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(chat.rows) { row in
                        switch row.content {
                        case .user(let text):
                            Text(text).bold()
                        case .assistant(let message):
                            Text(message.text)
                            if message.status.isStreaming {
                                ProgressView()
                            }
                        case .tool(let activity):
                            Label(activity.name, systemImage: "wrench")
                        }
                        .id(row.id)
                    }
                }
            }
            .onChange(of: chat.rows.last?.text) {
                guard let id = chat.rows.last?.id else { return }
                proxy.scrollTo(id, anchor: .bottom)
            }
        }
        TextField("Message", text: $chat.draft)
        Button("Send") {
            sendTask = Task { await chat.send(using: model) }
        }
        .disabled(!chat.canSend)
        .onDisappear {
            chat.stop()
            sendTask?.cancel()
        }
    }
}
```

## Rendering and coalescing

Fast providers can emit many small deltas per frame. `ChatModel` buffers incoming text and
applies it to the assistant row at most once per `renderInterval` (33 ms by default, about
30 frames per second). Pending text is always flushed before any non-text event and before
the turn ends, so coalescing never drops a delta. Pass `renderInterval: .zero` to
`ChatModel(conversation:renderInterval:)` to apply every delta immediately.

## Where the code lives

`ChatModel`, `ChatRow`, `AssistantStatus`, `ToolActivity` and `ChatView` live in the
`SwiftAgentKitUI` product. The product depends on SwiftUI and Observation and is never a
transitive dependency of the core target or providers. The full recipe stays in this target
until two real apps justify a shared reducer product.
