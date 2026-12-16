# Getting started

Add SwiftAgentKit to a macOS 14+ or iOS 17+ app or a Swift 6.2+ server package, create a
model handle, and call `generateText` or `streamText`.

## Add the package

Add SwiftAgentKit as a package dependency and link the products you use:

| Product | Purpose |
| --- | --- |
| `SwiftAgentKit` | Core models, generation, streaming, schemas, tools and runtime. Swift and Foundation only. |
| `SwiftAgentKitOpenAI` | OpenAI Responses, OpenAI Chat and OpenAI-compatible servers, plus embeddings. |
| `SwiftAgentKitAnthropic` | Anthropic Messages. |
| `SwiftAgentKitApple` | Apple Foundation Models on iOS/iPadOS 26+ or macOS 26+. |
| `SwiftAgentKitMacros` | The `@Schema` macro for deriving schemas from `Codable` types. |
| `SwiftAgentKitUI` | An observable chat presentation model and a minimal chat view for SwiftUI. |

Keys and model IDs belong to your application's configuration. Put a developer-owned cloud
key on a trusted server or backend; never ship it inside a distributed app.

## Generate text

```swift
import SwiftAgentKit
import SwiftAgentKitOpenAI

let openAI = OpenAIProvider(apiKey: serverAPIKey)
let model = openAI.responses("gpt-4.1")

let answer = try await generateText(
    model: model,
    prompt: "Summarize why the sky is blue in two sentences."
)
print(answer.text)
print(answer.finishReason, answer.usage)
```

Pass `instructions:` for system or developer instructions. Pass history with
`messages: [.user("…"), .assistant("…"), .user("…")]` or continue a stored
``Conversation`` with `conversation:`. Provide exactly one of `prompt`, `messages` or
`conversation`; anything else throws a configuration ``AIError``.

## Stream text

```swift
let stream = streamText(model: model, prompt: "Tell a one-paragraph story.")
defer { stream.cancel() }

var draft = ""
for try await event in stream {
    switch event {
    case .textDelta(let delta):
        draft += delta
    case .textSnapshot(let text):
        draft = text
    case .finish(let result):
        print(result.finishReason, result.usage.outputTokens as Any)
    default:
        break
    }
}
```

A delta is an appendable text fragment, not necessarily one tokenizer token. A snapshot
replaces the whole current-step rendering when a provider revises its output. Every
successful stream emits exactly one `.finish(result)` followed by the end of the sequence;
failure or cancellation throws and emits no successful finish. The stream is cold and
single-consumer: iteration starts the work, a second iterator fails explicitly, and you must
call `cancel()` (for example with `defer`) when ending iteration early.

## Conversations

The SDK keeps no hidden state. Requests are stateless unless you pass a ``Conversation``,
and results return the conversation to store or continue:

```swift
let first = try await generateText(model: model, prompt: "Remember the number 41.")
let second = try await generateText(
    model: model,
    conversation: first.conversation.appending(.user("Add one."))
)
print(second.text)
```

A conversation carries an opaque ``ModelContinuation`` for lossless replay with the same
provider and model. Switching providers requires an explicit
`conversation.portable`, which drops provider-specific state; using a foreign continuation
throws instead of silently translating it.

## Runnable examples

The repository's `Examples/` directory contains a small command-line example per provider
(OpenAI Responses, OpenAI-compatible, Anthropic, Apple Foundation Models) plus an offline
`BasicExample` that runs text, streaming, tools and structured output against the scripted
mock model with no API key. Provider examples read keys and model IDs from environment
variables and fail loudly when one is missing.

## Next steps

- <doc:ToolsAndAgents>: define typed tools and run a bounded multi-step agent.
- <doc:StructuredOutput>: request validated `Codable` output with native schemas.
- <doc:Providers>: choose and configure a provider.
- <doc:StreamingInSwiftUI>: drive a streaming chat screen with `SwiftAgentKitUI`.
