# Providers

Providers are stateless values that create model handles conforming to ``LanguageModel``.
Every handle carries its provider/model ``ModelIdentity``, its ``ModelCapabilities`` and its
configuration. Capabilities are checked before any transport call, and provider rejections
surface as ``AIError`` values with stable kinds.

## Capability matrix

| Provider | Text | Streaming | Tools | Structured output | Embeddings |
| --- | --- | --- | --- | --- | --- |
| OpenAI Responses | Yes | Yes | Yes | Yes | via OpenAI embeddings |
| OpenAI Chat | Yes | Yes | Yes | Yes | via OpenAI embeddings |
| OpenAI-compatible | Yes | Yes | Opt-in | Opt-in | Opt-in |
| Anthropic Messages | Yes | Yes | Yes | Yes | — |
| Apple Foundation Models | Yes | Yes | Yes, native bridge | Yes | — |

## OpenAI

Create a provider with your API key, then create handles with `responses(_:)`,
`chat(_:)` or `embedding(_:)`:

```swift
import SwiftAgentKitOpenAI

let openAI = OpenAIProvider(apiKey: serverAPIKey)
let model = openAI.responses("gpt-4.1")   // Responses API, the default OpenAI handle
let chat = openAI.chat("gpt-4.1")         // Chat Completions API
```

**Responses** is the default handle. It maps `response.output_text.delta`, item and argument
events, terminal outcomes and usage. Requests send `store: false` by default and preserve
ordered response items and encrypted reasoning context for stateless same-model replay
(`OpenAIResponsesOptions`). Refusals and incomplete responses are reported explicitly.

**Chat Completions** maps choice 0, text and tool deltas by index, finish reasons and the
optional final usage chunk. Configure it with `OpenAIChatOptions`.

**OpenAI-compatible servers** such as Ollama (`http://127.0.0.1:11434/v1`) and LM Studio
(`http://127.0.0.1:1234/v1`) use a separate client. The supplied base URL keeps its path
prefix such as `/v1`, and each endpoint is appended once. HTTPS is required except for
loopback hosts; non-loopback cleartext HTTP requires the explicit `allowsCleartextHTTP`
opt-in, and credentials are never forwarded to a different redirect origin.

```swift
let local = try OpenAICompatibleProvider(
    baseURL: URL(string: "http://127.0.0.1:11434/v1")!
).chat("llama3.2")
```

Compatible servers advertise streaming text only by default. Opt into features the server
supports for a particular model with `OpenAICompatibleCapabilities`:

```swift
let provider = try OpenAICompatibleProvider(
    baseURL: URL(string: "http://127.0.0.1:1234/v1")!,
    capabilities: OpenAICompatibleCapabilities(
        tools: true,
        structuredOutput: true,
        streamedUsage: true
    )
)
let local = provider.chat("qwen2.5-7b-instruct")
```

An API key is optional for compatible servers; pass `apiKey:` when the server requires a
bearer token. On iOS, `127.0.0.1` is the device running the app; use an app backend or a
trusted reachable host instead.

## Anthropic Messages

```swift
import SwiftAgentKitAnthropic

let claude = AnthropicProvider(apiKey: anthropicKey).model("claude-sonnet-4-5")
```

Requests map instructions to the top-level `system` field, require `max_tokens` (default 4096,
configurable on the provider) and send the version and key headers. Streaming maps
`message_start`, indexed `content_block_*` events including `input_json_delta`, cumulative
`message_delta` usage, `message_stop` and in-stream errors. Tool results are returned as
adjacent, ordered `tool_result` blocks with their `tool_use_id` and error flags, and signed
thinking blocks are preserved for same-model replay when returned.

Native structured output uses `output_config.format` with `json_schema`; strict custom tools
are used where supported. Local schema validation is always applied regardless. Pass a
narrower `ModelCapabilities` to `model(_:capabilities:)` for models that do not support strict
tools or structured output; unsupported requests fail before transport.

## Apple Foundation Models

```swift
import SwiftAgentKitApple

if #available(iOS 26, macOS 26, *) {
    let onDevice = try AppleFoundationModelsProvider().onDevice()
    let localAnswer = try await generateText(model: onDevice, prompt: "Write a title.")
    print(localAnswer.text)
}
```

Apple Foundation Models requires iOS/iPadOS 26+ or macOS 26+ and an available Apple
Intelligence model. `onDevice(maxToolCalls:)` checks availability immediately and throws
an actionable ``AIError`` when the model is not eligible, not enabled or not ready. The
optional `maxToolCalls` parameter defaults to 16 and bounds native tool invocations per
model call.

Apple handles support text and guided structured output, both non-streamed and streamed
(`streamResponse`). Guided structured output emits partial snapshots that SwiftAgentKit still
validates through the portable schema before decoding.

**Tools.** Pass tools to `generateText`, `streamText` or `ToolLoopAgent` exactly as with any
other provider:

```swift
let onDevice = try AppleFoundationModelsProvider().onDevice(maxToolCalls: 8)
let answer = try await generateText(
    model: onDevice,
    prompt: "Which city does SFO serve?",
    tools: [airportTool]
)
```

SwiftAgentKit bridges the tools to Foundation Models' `Tool` protocol and executes them inside
Apple's `LanguageModelSession` under the hood. Each call still runs through the core schema
validation and typed decoding gate before the closure executes, so invalid inputs never reach
the closure. Because Apple owns dispatch, a streaming run emits the model's text events
without separate SDK `.toolCall` or `.toolResult` events, the run reports a single SDK step,
and the provider's `maxToolCalls` budget (default 16) bounds native calls. Portable
tool-call and tool-result history cannot be replayed into Apple sessions and is rejected;
omit earlier tool exchanges from portable history when continuing on Apple. Direct
`LanguageModel` calls with tool descriptors are rejected with `.unsupportedCapability`
because descriptors carry no executable closures.

Token usage is not reported by Apple in v2.0 and is returned as empty ``TokenUsage`` rather
than a fake zero.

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

Embedding handles return `[Float]` vectors in input order with optional usage and model ID.
`embedMany` batches at the handle's `batchLimit` and checks ordering, cardinality, finite values
and consistent non-empty dimensions before returning. A failed batch throws with no partial
result. OpenAI-compatible clients expose embeddings only when
`OpenAICompatibleCapabilities.embeddings` is enabled; otherwise creating the handle throws
`.unsupportedCapability`.

## Aliases and switching providers

A ``ModelRegistry`` is an immutable dictionary of app-chosen aliases. Unknown aliases throw a
configuration error; there is no hidden default, discovery request or provider fallback.

```swift
let models = ModelRegistry(languageModels: [
    "writing": openAI.responses("gpt-4.1"),
    "analysis": claude,
    "local": local,
])
let selected = try models.languageModel(named: "local")
```

Same-provider continuation uses the opaque ``ModelContinuation`` attached to a
``Conversation``. Keep that payload out of logs and UI. Switching providers requires
`conversation.portable`, which exports text-only history and intentionally drops tool,
reasoning and cache continuity; adapters reject foreign continuation envelopes instead of
translating them.
