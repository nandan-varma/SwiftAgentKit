# SwiftAgentKit 2.0

The Swift equivalent of the best parts of the Vercel AI SDK: one short, provider-independent path from prompt to text, typed data or a bounded tool run.

SwiftAgentKit 2.0 is a from-scratch rewrite built around a small contract shared by every provider: supported requests behave the same way everywhere, and unsupported combinations fail explicitly before any network call. It uses Swift 6 strict concurrency, `Codable` values, `Sendable` closures, cancellation, `AsyncSequence` and Observation. There are no provider-specific event types in application code and no v1 compatibility shims.

## Why Swift?

For one provider and one call, a direct HTTP client or a vendor SDK is simpler. SwiftAgentKit pays off when the app and its inference code share data models, or when the app ships on-device:

- **Types at compile time.** Tool inputs and structured outputs are `Codable & Sendable` Swift values; a schema is a typed `Schema` value or derived by the `@Schema` macro, never a raw JSON blob.
- **Concurrency that matches the UI.** A consuming task owns cancellation, streams are cold single-consumer `AsyncSequence`s, and the SwiftUI presentation model stays on the main actor.
- **One boundary, many providers.** Swapping OpenAI, Anthropic, an OpenAI-compatible local server or Apple Foundation Models is swapping a model handle. Wire differences stay inside each provider target.
- **Portable core.** Swift servers can keep cloud keys and mobile apps can use the same DTOs and contract. Core, OpenAI, Anthropic and the `@Schema` macro build and test on Linux with only Foundation and FoundationNetworking.
- **An intentionally closed schema subset.** Validation happens locally before decoding or executing a tool, even when a provider's wire schema is only advisory. Missing features fail with a keyword and JSON Pointer instead of silently degrading.
- **Offline-testable by default.** Scripted models, injected HTTP transports and checked-in fixtures let the whole suite run with no API keys and no network.

## Requirements

- Swift 6.2 or newer, Swift 6 language mode.
- macOS 14+ or iOS/iPadOS 17+ for core, HTTP providers and `SwiftAgentKitUI`.
- Ubuntu 24.04 (x86_64 or arm64) for `SwiftAgentKit`, `SwiftAgentKitOpenAI`, `SwiftAgentKitAnthropic`, `SwiftAgentKitMacros` and `SwiftAgentKitTesting`.
- Apple Foundation Models requires iOS/iPadOS 26+ or macOS 26+ with an available Apple Intelligence model. The optional provider target compiles only where `FoundationModels` is available.
- No API keys or paid calls are needed to build or test the package.

## Installation

Add the package with Swift Package Manager:

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/nandan-varma/SwiftAgentKit.git", from: "2.0.0"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "SwiftAgentKit", package: "SwiftAgentKit"),
            .product(name: "SwiftAgentKitOpenAI", package: "SwiftAgentKit"),
            // Optional products:
            // .product(name: "SwiftAgentKitAnthropic", package: "SwiftAgentKit"),
            // .product(name: "SwiftAgentKitApple", package: "SwiftAgentKit"),
            // .product(name: "SwiftAgentKitMacros", package: "SwiftAgentKit"),
            // .product(name: "SwiftAgentKitUI", package: "SwiftAgentKit"),
            // .product(name: "SwiftAgentKitTesting", package: "SwiftAgentKit"),
        ]
    ),
]
```

Keys and model IDs come from your application's configuration. Put a developer-owned cloud key on a trusted server; never ship it inside a distributed app.

## Quick start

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

`generateText` returns a `GenerationResult<String>` with `text`, `finishReason`, `usage`, `steps` and `conversation`. The SDK never saves or mutates your history: pass a `Conversation` or result conversation back explicitly.

### Instructions and conversation history

```swift
let first = try await generateText(
    model: model,
    prompt: "Remember that the project is called Aurora.",
    instructions: "Answer in one short sentence."
)

let second = try await generateText(
    model: model,
    conversation: first.conversation.appending(.user("What is the project called?"))
)
print(second.text)
```

You can also pass portable history with `messages: [.user("…"), .assistant("…"), .user("…")]`. Pass exactly one of `prompt`, `messages` or `conversation`. A conversation carries an opaque `ModelContinuation` for lossless same-model replay; switching providers requires `conversation.portable`, which keeps text-only history and intentionally drops provider-specific state.

### Streaming text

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

A delta is an appendable fragment, not necessarily one tokenizer token. A snapshot replaces the whole current-step rendering when a provider revises its output. Every successful stream emits exactly one `.finish(result)`; failure or cancellation throws and emits no successful finish. Streams are cold and single-consumer: the first iterator starts work, a second fails explicitly, and `cancel()` (for example in `defer`) is the clean way to stop early.

## Structured output

```swift
struct Recipe: Codable, Sendable {
    let title: String
    let ingredients: [String]
}

let recipeOutput = Output.object(
    Recipe.self,
    name: "recipe",
    schema: .object([
        "title": .required(.string()),
        "ingredients": .required(.array(of: .string())),
    ])
)

let recipe = try await generateText(
    model: model,
    prompt: "Make a short pancake recipe.",
    output: recipeOutput
).output
print(recipe.title, recipe.ingredients)
```

The provider must support native schema-constrained generation; there is no prompt-only JSON fallback. The SDK always parses the final JSON, validates it locally against the same `Schema`, then decodes your `Decodable` type. Refusal, truncation, invalid JSON, schema violations and decoding mismatches are distinct `AIError.Kind` outcomes. `Output.array(_:name:elementSchema:)` and `Output.enumeration(_:name:cases:)` cover top-level arrays and string enums.

Stream a structured result with replaceable partial snapshots:

```swift
let recipes = streamText(
    model: model,
    prompt: "Make a short pancake recipe.",
    output: recipeOutput
)
defer { recipes.cancel() }

for try await event in recipes {
    switch event {
    case .partial(let snapshot):
        print(snapshot) // JSONValue preview of complete fields seen so far
    case .finish(let result):
        print(result.output.title) // validated Recipe
    default:
        break
    }
}
```

### Derive schemas with `@Schema`

Add the `SwiftAgentKitMacros` product. The macro derives `AISchemaRepresentable.aiSchema` for concrete `Codable` structs and `String`-backed enums using the same `Schema` builder and validator as handwritten schemas:

```swift
import SwiftAgentKitMacros

/// A book in the catalog.
@Schema
struct Book: Codable, Sendable {
    /// The display title.
    let title: String
    /// Chapter titles in reading order.
    let chapters: [String]
    /// Optional publication date.
    let published: Date?
}

let bookOutput = Output.object(Book.self, name: "book", schema: Book.aiSchema)
```

Doc comments on the type and stored properties become schema descriptions via `.describe(_:)`; descriptions are sent to providers that support them and ignored by local validation. `Date` maps to an ISO-8601 string with `"format": "date-time"`; structured output and tool input decoding use `JSONDecoder.DateDecodingStrategy.iso8601`, and tool outputs encode dates as ISO-8601 strings. `.describe(_:)` also works on handwritten schemas:

```swift
let schema: Schema = .object([
    "name": .required(.string().describe("The person's full name.")),
    "due": .required(.string(format: .dateTime).describe("ISO-8601 due date.")),
])
```

The supported subset is closed: objects with required/optional named fields, arrays with item bounds, strings (allowed values, length bounds, `date-time` format), booleans, finite numbers, exact integers, nullable nodes and description metadata. There are no coercions, arbitrary unions, pattern keywords or `$ref` resolution. Generics, recursion, custom `Codable`, dictionaries, sets, tuples and functions are rejected by the macro with a compiler diagnostic at the offending declaration.

## Tools and agents

```swift
struct AirportInput: Codable, Sendable { let code: String }
struct Airport: Codable, Sendable { let city: String }

let airport = tool(
    "lookup_airport",
    description: "Look up the city for SFO or JFK.",
    input: AirportInput.self,
    schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
) { input, context in
    Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
}

let agent = try ToolLoopAgent(
    model: model,
    tools: [airport],
    instructions: "Use lookup_airport for airport questions.",
    stopWhen: .stepCount(4)
)
let reply = try await agent.generate(prompt: "Which city does SFO serve?")
print(reply.text)
```

Every tool call validates the raw JSON against the tool's `Schema` and decodes the typed input before the closure runs; invalid input, decoding failures, closure errors and encoding failures become typed `ToolOutcome.failure` results with redacted model-facing messages. Duplicate tool names fail when the agent is created. `ToolContext` carries `runID`, `step` and `callID` so applications can enforce idempotency and permissions.

Stream a tool run with normalized events:

```swift
let run = agent.stream(prompt: "Which city does SFO serve?")
defer { run.cancel() }

for try await event in run {
    switch event {
    case .stepStarted(let number):
        print("Step", number)
    case .toolInputStarted(let started):
        print("Preparing", started.name)
    case .toolInputDelta(let delta):
        print(delta.delta, terminator: "")
    case .toolCall(let call):
        print("Requested:", call.name)
    case .toolResult(let result):
        print("Tool completed:", result.callID, "failed:", result.isError)
    case .stepFinished(let step):
        print("Step finished:", step.finishReason)
    case .textDelta(let text):
        print(text, terminator: "")
    case .finish(let result):
        print("\n", result.finishReason, result.usage)
    default:
        break
    }
}
```

Every run has a hard default budget of eight model steps and 16 tool proposals, including rejected inputs. Stop conditions can tighten the step limit with `.stepCount(_:)`, combine conditions with `.any([…])`, or use a pure `@Sendable` predicate over a read-only `RunSnapshot`. Budget and stop-condition stops are successful results with `.stepLimit`, `.toolLimit` or `.stopCondition` finish reasons and `pendingToolCalls` for proposals that were not executed. Tool batches execute sequentially in model order, at most once per accepted call within a run. Explicit `stopWhen` is rejected with `.unsupportedCapability` when tools are dispatched natively by the model adapter, because the runner cannot intercept those calls before dispatch; use the native budget such as Apple's `maxToolCalls` instead.

```swift
struct DocumentedTool: Codable, Sendable { let text: String }

let summarizer = tool(
    "summarize",
    description: "Summarize one document.",
    input: DocumentedTool.self,
    schema: .object(["text": .required(.string())])
) { input, _ in
    input.text.split(separator: " ").prefix(12).joined(separator: " ")
}

let strictAgent = try ToolLoopAgent(
    model: model,
    tools: [summarizer],
    stopWhen: .any([
        .stepCount(5),
        .custom { snapshot in snapshot.totalToolProposals >= 3 },
    ])
)
```

## Providers

| Provider | Handle | Streaming | Tools | Structured output | Embeddings | Requirements |
| --- | --- | --- | --- | --- | --- | --- |
| OpenAI Responses | `openAI.responses(modelID)` | Yes | Yes | Yes | via OpenAI embeddings | API key |
| OpenAI Chat | `openAI.chat(modelID)` | Yes | Yes | Yes | via OpenAI embeddings | API key |
| OpenAI-compatible (Ollama, LM Studio) | `OpenAICompatibleProvider(...).chat(modelID)` | Yes | Opt-in | Opt-in | Opt-in | Base URL; key optional |
| Anthropic Messages | `AnthropicProvider(apiKey:).model(modelID)` | Yes | Yes | Yes | — | API key |
| Apple Foundation Models | `AppleFoundationModelsProvider().onDevice()` | Yes | Yes, native bridge | Yes | — | iOS/iPadOS 26+ or macOS 26+, Apple Intelligence |

Every handle exposes `identity`, `capabilities` and the same `LanguageModel` contract. Capability mismatches fail with `.unsupportedCapability` before any transport call.

### OpenAI Responses, Chat and compatible servers

```swift
let openAI = OpenAIProvider(apiKey: serverAPIKey)
let responsesModel = openAI.responses("gpt-4.1") // Responses API, store: false by default
let chatModel = openAI.chat("gpt-4.1")            // Chat Completions
let embeddingModel = openAI.embedding("text-embedding-3-small")
```

OpenAI Responses maps `response.output_text.delta`, item and argument events, terminal outcomes and usage, and sends `store: false` by default. Same-model continuation preserves ordered response items and encrypted reasoning context for stateless replay. Chat Completions maps choice 0, text/tool deltas by index, finish reasons and the optional final usage chunk.

```swift
let local = try OpenAICompatibleProvider(
    baseURL: URL(string: "http://127.0.0.1:11434/v1")! // Ollama; LM Studio: http://127.0.0.1:1234/v1
).chat("llama3.2")

let capableLocal = try OpenAICompatibleProvider(
    baseURL: URL(string: "http://127.0.0.1:1234/v1")!,
    capabilities: OpenAICompatibleCapabilities(
        tools: true,
        structuredOutput: true,
        streamedUsage: true
    )
).chat("qwen2.5-7b-instruct")
```

Compatible servers advertise streaming text only by default; opt into tools, structured output, streamed usage or embeddings with `OpenAICompatibleCapabilities`. The supplied `/v1` prefix is kept and each endpoint is appended once. HTTPS is required except for loopback; non-loopback cleartext HTTP requires `allowsCleartextHTTP: true`. Same-origin redirects are followed; redirects that change scheme, host or port are rejected with a transport `AIError` before credentials or request bodies reach the new origin. On iPhone, `127.0.0.1` is the phone itself; use an app backend or a trusted reachable host.

### Anthropic Messages

```swift
import SwiftAgentKitAnthropic

let claude = AnthropicProvider(apiKey: anthropicKey).model("claude-sonnet-4-5")
let claudeAnswer = try await generateText(model: claude, prompt: "Explain actors in one sentence.")
print(claudeAnswer.text)
```

Anthropic requests map instructions to the top-level `system` field, require `max_tokens` (4096 by default, configurable on the provider), and send `anthropic-version` and `x-api-key` headers. Streaming maps `message_start`, indexed `content_block_*` events including `input_json_delta`, cumulative `message_delta` usage, `message_stop` and in-stream errors. Tool results are returned as adjacent ordered `tool_result` blocks, and signed thinking blocks are preserved for same-model replay. Structured output uses `output_config.format` with `json_schema`; strict tool schemas are used where supported, with local validation always applied. Pass narrower `capabilities` to `model(_:capabilities:)` for models without those features.

### Apple Foundation Models

```swift
import SwiftAgentKitApple

if #available(iOS 26, macOS 26, *) {
    let onDevice = try AppleFoundationModelsProvider().onDevice()
    let localAnswer = try await generateText(
        model: onDevice,
        prompt: "Write a title for a note about Swift concurrency."
    )
    print(localAnswer.text)
}
```

Apple handles support text and guided structured output, non-streamed and streamed. `onDevice(maxToolCalls:)` checks `SystemLanguageModel.default.availability` immediately and throws an actionable `AIError` when Apple Intelligence is not eligible, not enabled or not ready; `maxToolCalls` defaults to 16. An explicit `stopWhen` combined with Apple's native tools is rejected with `.unsupportedCapability` before the session starts; use `maxToolCalls` to bound native tool invocations.

Tools use the same call sites as every other provider:

```swift
if #available(iOS 26, macOS 26, *) {
    let onDevice = try AppleFoundationModelsProvider().onDevice(maxToolCalls: 8)
    let localReply = try await generateText(
        model: onDevice,
        prompt: "Which city does SFO serve?",
        tools: [airport]
    )
    print(localReply.text)
}
```

SwiftAgentKit bridges the registered tools to Foundation Models' native `Tool` protocol and runs them inside Apple's `LanguageModelSession` under the hood; each call still passes through the core schema validation and typed decoding gate before the closure executes. Because Apple owns tool dispatch, a streaming run emits the model's text events without separate SDK `.toolCall`/`.toolResult` events, the result reports one SDK step, and `maxToolCalls` bounds native calls per invocation. Explicit `stopWhen` is rejected with `.unsupportedCapability` for Apple runs with tools; `maxToolCalls` is the native control. Portable tool-call and tool-result history cannot be replayed for Apple sessions and is rejected. Token usage is not reported by Apple in v2.0 and is returned as empty `TokenUsage`.

## Embeddings

```swift
let embeddings = openAI.embedding("text-embedding-3-small")
let saved = try await embedMany(
    model: embeddings,
    values: ["Swift concurrency", "SwiftUI observation"]
)
let query = try await embed(model: embeddings, value: "Sendable types")
print(saved.embeddings.count, query.embedding.count)
```

`EmbeddingModel` returns `[Float]` vectors in input order plus optional usage and model ID. `embedMany` batches at `batchLimit` and validates ordering, cardinality, finite values and consistent non-empty dimensions before returning; a failed batch throws with no partial result.

## Runtime: retries, timeouts, middleware and telemetry

```swift
let runtime = AIRuntime(
    retry: .exponential(maxRetries: 2),
    timeout: .seconds(60),
    middleware: [.transformRequest { request in
        var request = request
        request.maxOutputTokens = 400
        return request
    }],
    telemetry: { event in
        print("AI \(event.name), run \(event.runID), status \(event.status?.rawValue ?? "n/a")")
    }
)
let concise = try await generateText(model: model, prompt: "Define SSE.", runtime: runtime)
```

The default retry policy makes two additional attempts on initial retryable transport failures and transient HTTP statuses (`429`, `500`, `502`, `503`, `504`, Anthropic `529`), with jitter and `Retry-After` capped by the run deadline. It never retries validation, authentication, cancellation, tool closures, native tool invocations unless the adapter proves no tool ran, or a model request that already exposed output. One end-to-end deadline covers backoff, transport, parsing and tools; an optional `idleTimeout` bounds byte streams, and an idle timeout surfaces as a typed `.timeout(.stream)` error rather than cancellation. `URLSessionHTTPTransport` caps buffered response bodies while reading (`maxResponseBytes`, default 1 MiB) and rejects oversized bodies with `.streamCapacity`; `OpenAIProvider`, `OpenAICompatibleProvider` and `AnthropicProvider` accept `streamLimits: StreamLimits(maxStepBytes:)` (default 8 MiB) to bound cumulative text, tool-argument and thinking bytes accumulated per streamed step, failing with `.streamCapacity` on overflow. `Middleware.transformRequest` runs once per step before final validation; `.wrapGenerate` and `.wrapStream` can wrap one model invocation but cannot call `next` twice. Telemetry is off by default, scoped per runtime, and carries redacted identifiers, timing, status categories and known usage — never prompts, keys, messages, tool arguments or results. Bridge the sink to `os.Logger`, swift-log or an OpenTelemetry tracer in your app.

## Model registry and provider switching

```swift
let models = ModelRegistry(languageModels: [
    "writing": model,
    "analysis": claude,
    "local": local,
])
let selected = try models.languageModel(named: "local")
```

A `ModelRegistry` is an immutable dictionary of app-selected handles. Unknown aliases throw a configuration error; there is no hidden default, discovery request or provider fallback. To move a conversation between providers, call `conversation.portable`: it keeps text history and drops tool, reasoning and cache continuity. Adapters reject foreign continuation envelopes instead of translating them.

## SwiftUI chat

Add `SwiftAgentKitUI` for a small, observable chat presentation model and a ready-made chat view:

```swift
import SwiftAgentKit
import SwiftAgentKitUI
import SwiftUI

struct ContentView: View {
    @State private var chat = ChatModel()
    let model: any LanguageModel

    var body: some View {
        ChatView(chat: chat, model: model, instructions: "Answer in two short sentences.")
    }
}
```

`ChatModel` consumes normalized `StreamEvent` values and projects them into `ChatRow` values with stable IDs: user, assistant (`.streaming`, `.finished`, `.cancelled`, `.failed`) and tool activity rows. Rows are presentation state, not model history, so a failed or partial reply never adds a fake `ModelMessage`. Text updates are coalesced to at most one row mutation per `renderInterval` (33 ms by default) without dropping deltas. Use `chat.send(using:)`, `chat.stop()` and `chat.retry(using:)`; errors surface in `chat.error` as a safe `ChatFailure`.

## Errors

Every failure is an `AIError` with a stable `kind`, safe message, provider/model identifiers and, where relevant, request ID, JSON Pointer, validation issues and retry hint. Kinds cover configuration/capability, provider status/authentication/quota/rejection, transport, timeout phase, malformed protocol, invalid JSON, schema, decoding, refusal, incomplete object, stream capacity and stream reuse. Caller cancellation stays `CancellationError`, and timeouts are classified separately. JSON number tokens that would lose decimal precision when converted to `Double` are rejected with `.invalidJSON`; tool calls proposed in an incomplete step (`.length`, `.contentFilter` or `.refusal`) are rejected before dispatch. Raw provider payloads, prompts, credentials and tool arguments are never included in default descriptions; credential-bearing provider handles redact their descriptions and reflection.

## Testing without keys or network

Tests use mocks and checked-in fixtures only: no API keys, no live network calls. Build a scripted model with `MockLanguageModel` (public in core) or inject an `HTTPTransport` to replay requests and responses deterministically:

```swift
let mock = MockLanguageModel(replies: [
    .step(ModelStep(text: "Blue skies come from Rayleigh scattering."))
])
let mockReply = try await generateText(model: mock, prompt: "Why is the sky blue?")
print(mockReply.text)
```

## Examples

The `Examples/` package contains runnable command-line demos:

```sh
swift run --package-path Examples BasicExample   # offline, no key: text, streaming, tools, structured output
swift run --package-path Examples OpenAIExample
swift run --package-path Examples AnthropicExample
swift run --package-path Examples OpenAICompatibleExample
swift run --package-path Examples AppleExample
```

Provider examples read their API key and model ID from the environment and fail loudly when one is missing. See `Examples/README.md`.

## Documentation and development

The DocC catalog lives in `Sources/SwiftAgentKit/Documentation.docc`. The repository's tests cover core generation and streaming, schema validation, tool loops, macro expansion, provider request/response fixtures, and the SwiftUI presentation model. Run everything locally with:

```sh
swift build
swift test
swift build --package-path Examples
```

On Linux only the Foundation-based products are built and tested. See `AGENTS.md` for contributor and agent guidance and `CHANGELOG.md` for the 2.0.0 release notes.
