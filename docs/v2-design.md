# SwiftAgentKit v2 design

**Status:** Proposed · **Research snapshot:** December 15, 2026 · **Baseline:** `8a27f0d`

Build the Swift equivalent of the best parts of Vercel AI SDK: one short path from prompt to text, typed data, or a bounded tool run. Use Swift's own strengths: `Codable` values, `Sendable` closures, cancellation, `AsyncSequence`, and Observation. The differentiator is a small, testable contract across providers: supported requests have the same semantics, and unsupported combinations fail explicitly.

## What we are building

- **Core:** stateless generation, real streaming, native structured output with local validation, bounded application-defined tool loops, explicit conversation history, and a transport-free test model.
- **Platforms:** Swift 6.2 minimum in Swift 6 language mode, tested on 6.2 and current stable 6.4. macOS 14+ and iOS/iPadOS 17+ for core, HTTP providers and the SwiftUI recipe; those floors also cover Observation. Ubuntu 24.04 x86_64 for core and HTTP providers, including incremental streaming. The optional Apple provider requires iOS/iPadOS 26+ or macOS 26+ and an available Apple Intelligence model. Apple token usage is absent in v2.0; adopting its OS 27 reporting must preserve the Xcode 26 build. CI uses Xcode 26 for the minimum SDK and Xcode 27 for current SDK checks. Deployment targets do not require the build machine to run those OS versions.
- **Non-goals:** a REST API mirror, a hosted agent runtime, a workflow engine, remote tool discovery, a chat UI kit, or a provider gateway. No Windows, watchOS, tvOS, or visionOS support claims until they have a CI lane or an explicit support plan.
- **Release bar:** each feature in the support table must have request and response fixtures, at least one shipped example, and a failure-path test. “Supported” means the documented subset, not every feature of every model.

### What the research changed

| Reference | What it does today | Decision for SwiftAgentKit |
| --- | --- | --- |
| [Vercel AI SDK 7](https://vercel.com/changelog/ai-sdk-7), [v7 migration guide](https://ai-sdk.dev/docs/migration-guides/migration-guide-7-0), [npm release](https://www.npmjs.com/package/ai/v/7.1.7) | Stable major 7 (`ai@7.1.7` at review). `generateText` and `streamText` accept `Output.object`; legacy `generateObject`/`streamObject` are deprecated. `textStream`, the full event `stream` (formerly `fullStream`), and `partialOutputStream` are projections of a run. `tool` takes an `inputSchema` and an executor; `ToolLoopAgent` and `stopWhen: isStepCount(n)` handle multi-step calls. | Use `generateText`/`streamText` with typed `output:` overloads. Give Swift callers an ordered event stream, bounded `ToolLoopAgent`, and ordinary closures. Skip aliases for names the reference SDK is retiring. |
| [Vercel middleware](https://ai-sdk.dev/docs/ai-sdk-core/middleware), [registry](https://ai-sdk.dev/docs/ai-sdk-core/provider-management), [telemetry](https://ai-sdk.dev/v7/docs/ai-sdk-core/telemetry), [embeddings](https://ai-sdk.dev/docs/reference/ai-sdk-core/embed-many), [UI messages](https://ai-sdk.dev/v7/docs/reference/ai-sdk-core/ui-message) | Middleware transforms params and wraps generation/streaming. Registry resolves provider/model IDs and aliases. OpenTelemetry is opt-in via `@ai-sdk/otel` in v7. `embed`/`embedMany` use a separate model interface. `ModelMessage` represents model input; `UIMessage` carries presentation parts and metadata. | Keep direct model handles the default; add a value registry for configured aliases. Separate embedding and chat presentation state from model I/O. Offer a redacted instrumentation hook instead of a global telemetry registry or a React wire format. |
| [MacPaw/OpenAI](https://github.com/MacPaw/OpenAI/tree/0.6.1), [SwiftAnthropic](https://github.com/jamesrochabrun/SwiftAnthropic/tree/2.2.2), [AIProxySwift](https://github.com/AIProxyTeam/AIProxySwift) | MacPaw exposes OpenAI Responses and Chat streams, embeddings, and configurable transport/middleware. SwiftAnthropic exposes typed Messages events, including partial input JSON and signatures. AIProxy covers many providers and offers direct or protected proxy calls; it includes a tool-call accumulator for Anthropic. | These are good choices for vendor-specific coverage or managed key protection. Win on provider-independent typed tools, final output validation, consistent stop/cancel behavior and a reusable offline conformance suite. Do not nest three unrelated networking and retry stacks. |
| [teunlao/swift-ai-sdk](https://github.com/teunlao/swift-ai-sdk/tree/v0.20.0), [zaidmukaddam/swift-ai-sdk](https://github.com/zaidmukaddam/swift-ai-sdk/tree/0.3.0) | Two direct Swift competitors already offer familiar generation/streaming, tools and structured output. The larger port already offers typed `Codable` schemas, provider-specific options, and mocks. An API that just renames v1 will add little. | Win on fewer concepts and reproducible behavior. Require three acceptance demos: change providers by swapping a model handle, stream a validated tool round trip without provider event casts, and run both flows against fixtures with no keys. Compare the cold-build cost and typed-schema failure diagnostics before making any “best” claim. |

## Public API: README-to-be

These examples define the proposed call sites. The symbols are design targets. Keys and model IDs come from application configuration. Put a developer-owned cloud key on a trusted server, never inside a distributed app.

### Text

```swift
import SwiftAgentKit
import SwiftAgentKitOpenAI

let openAI = OpenAIProvider(apiKey: serverAPIKey)
let model = openAI.responses(modelID)

let answer = try await generateText(
    model: model, prompt: "Summarize why the sky is blue in two sentences."
)
print(answer.text)
print(answer.finishReason, answer.usage)
```

Use `messages: [.user("…"), .assistant("…"), .user("…")]` in place of `prompt:` when sending history; `instructions:` is separate from user content. `GenerationResult<Value>` provides `output`, `finishReason`, `usage`, `steps`, and `conversation`; `.text` is the `String` specialization. Requests can take a portable conversation from app storage or the previous result's `conversation` for lossless continuation with the same model. The SDK does not save or mutate application history.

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

A delta is an appendable text fragment, not necessarily one tokenizer token. Providers that stream snapshots can emit a delta for an exact prefix extension and use `.textSnapshot` to replace the whole current rendering on revision. In a tool loop, text events reset at `.stepStarted` and `result.text` is the final step's text, while `result.steps` retains earlier text. Each successful stream has exactly one `.finish(result)` followed by end of sequence. Failure or cancellation throws and emits no successful finish. `finishReason` distinguishes natural stop, output limit, refusal/content filter, SDK step/tool limits, a user stop condition, and a provider reason the SDK does not recognize. Preserve unknown reasons as metadata. The step result can also report a tool-call finish. Token fields are optional and distinct (input, output, total, cached input, reasoning output). Sum a field across steps only if every step reported it; do not substitute zero or double-count usage updates or reasoning tokens. Retry attempts are reported separately, since a failed attempt may still have cost.

### Structured output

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
        "ingredients": .required(.array(of: .string()))
    ])
)
let recipe = try await generateText(
    model: model, prompt: "Make a short pancake recipe.", output: recipeOutput
).output

let recipes = streamText(
    model: model, prompt: "Make a short pancake recipe.", output: recipeOutput
)
defer { recipes.cancel() }
for try await event in recipes {
    switch event {
    case .partial(let snapshot): print(snapshot)       // JSONValue, for preview
    case .finish(let result): print(result.output.title) // validated Recipe
    }
}
```

The object overload is SwiftAgentKit's `generateObject`/`streamObject` equivalent. The provider must support native schema-constrained generation. The SDK always parses and validates the final JSON and then decodes `Recipe`. Refusal, truncation, invalid JSON, invalid schema data and a `Decodable` mismatch are distinct outcomes. A partial snapshot is replaceable, can omit required keys, and carries only complete JSON values for the fields seen so far. No guarantee of a partial event for tiny outputs. Use an incremental scanner that tracks top-level member boundaries across quoted strings, escapes, nesting and UTF-8 splits; parse newly completed values with the same JSON parser used for final output. Apple's guided stream provides snapshots directly. The final event always uses the provider's terminal payload or complete buffered bytes, never a repaired preview. Tool loops and typed final output can ship independently; combining them in one request is a later capability.

**Schema derivation decision.** v2.0 uses one `Schema` value and makes it easy to declare once beside a DTO. `Codable` is a serialization contract and does not expose a reliable runtime schema for all types; encoding a guessed instance or reflecting on fields can miss optionals, custom keys and representations. In v2.1 add opt-in `@AISchema` via a macros product:

```swift
import SwiftAgentKitMacros

@AISchema
struct Book: Codable, Sendable {
    let title: String
    let chapters: [String]
}

let bookOutput = Output.object(Book.self, name: "book")  // uses Book.aiSchema
```

The attached macro emits `AISchemaRepresentable.aiSchema` using the same builder and validator as handwritten schemas. Start with concrete structs, synthesized `Codable`, primitive values, arrays, nested conforming structs, optionals and literal string `CodingKeys`. Diagnose generic, recursive, custom encoding or unknown field shapes, with the manual schema initializer as the escape hatch. `Optional` permits both absence and explicit `null` for schema input; an adapter can require an explicit nullable field on the wire where its strict mode demands it. Do not infer optionality from a property default. SwiftSyntax is versioned with toolchains; test the supported release range and macro expansion diagnostics. Keep it out of the v2.0 dependency graph; use a companion package if adding a macros product to the main package makes plain HTTP consumers resolve it anyway.

**Validation scope.** Start with closed named-field objects, required/optional fields, arrays, strings (including enum and length), booleans, finite numbers and integers (including bounds), and nullable nodes. Implement the supported JSON Schema subset as an algebraic `Schema`, rather than accepting raw documents and ignoring unknown keywords. No implicit conversions, coercion, pattern implementations, arbitrary unions or `$ref` resolution. Bound document size/depth; reject duplicate object keys and unsupported numeric ranges during parsing. Validation issues include JSON Pointer and a safe reason code. Each remote or Apple adapter lowers the schema only where it can express the requested guarantee, including its own strict-mode limitations. Fail before calling the model on unsupported combinations; report the keyword/path. Some provider tool schemas are advisory, so the local gate is mandatory even where wire schemas are strict.

### Tools and multiple steps

```swift
struct AirportInput: Codable, Sendable { let code: String }
struct Airport: Codable, Sendable { let city: String }

let airport = tool(
    "lookup_airport",
    description: "Look up the city for SFO or JFK.",
    input: AirportInput.self,
    schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
) { input, _ in
    Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
}

let agent = try ToolLoopAgent(
    model: model,
    tools: [airport],
    stopWhen: .stepCount(4)
)
let reply = try await agent.generate(prompt: "Which city does SFO serve?")
print(reply.text)

let run = agent.stream(prompt: "Which city does SFO serve?")
defer { run.cancel() }
for try await event in run {
    switch event {
    case .stepStarted(let number): print("Step", number)
    case .toolCall(let call): print("Requested:", call.name)
    case .toolResult(let result): print("Tool completed:", result.callID)
    case .textDelta(let text): print(text, terminator: "")
    case .finish(let result): print(result.finishReason, result.usage)
    default: break
    }
}
```

`tool` infers a typed `Output: Encodable & Sendable` and erases the tool only at registration. `ToolContext` carries a run ID, step and SDK call ID, so apps can enforce an idempotency policy. Duplicate tool names fail at initialization. Events include `.toolInputStarted` and `.toolInputDelta` when the provider actually publishes argument fragments, `.toolCall` for a complete proposal, `.toolResult` for the disposition and `.stepFinished` for per-step usage and finish reason. Argument fragments trigger no side effects.

1. Preflight the model, tool descriptors and options. Decode the provider turn to a complete, ordered batch with stable call IDs. Reject bad framing, malformed argument JSON or conflicting/repeated call IDs as protocol errors before executing the batch.
2. Apply a finite default budget of eight model steps and 16 tool proposals, including rejected inputs. `stopWhen: .stepCount(4)` tightens the step limit; also support `.any([…])` and a pure `@Sendable` custom predicate over a read-only run snapshot. Evaluate after receiving a full step before dispatch, and again after a completed tool batch before another request. On the final allowed step, do not execute new proposals. A budget stop returns a partial result with an explicit finish reason and pending proposals; the resumable conversation contains only complete, provider-legal exchanges.
3. Resolve the registered tool; validate the raw JSON against its schema; decode to the typed input; check cancellation/deadline; then invoke the closure. Unknown tools, schema or decode failures, and closure errors become typed failure outcomes and redacted model-facing tool results when the protocol permits; invalid inputs never reach the closure. Do not forward arbitrary `localizedDescription`. Cancellation and deadlines terminate the run instead of becoming tool results. Encoding/size errors on the tool's result are typed failures and never cause an automatic re-execution. The next request includes exactly one outcome per call in the completed batch.
4. Execute sequentially in model order in v2.0, even when a model proposes several calls at once. Do not restart the run or repeat tools after a transient model error. Document at-most-once dispatch per accepted call within a run: this does not deduplicate retries by a caller, new calls with different IDs, or side effects that escaped before cancellation. Applications own permissions, idempotency and action confirmation; schema checking is shape validation.

## Providers

```swift
import Foundation
import SwiftAgentKitAnthropic

let claude = AnthropicProvider(apiKey: anthropicKey).model(claudeModelID)
let local = try OpenAICompatibleProvider(
    baseURL: URL(string: "http://127.0.0.1:11434/v1")!
).chat(localModelID)
// LM Studio: use http://127.0.0.1:1234/v1 and the loaded model's ID.

let models = ModelRegistry(languageModels: [
    "writing": model, "analysis": claude, "local": local
])
let selected = try models.languageModel(named: "local")
```

A registry is an immutable dictionary of app-selected handles, with a separate embedding namespace. Unknown aliases throw; there is no hidden default, discovery request or provider fallback. A handle carries its provider/model identity, capabilities, and explicit options. Known feature differences are checked before transport; compatible servers can opt into capabilities for a particular model, and real provider rejections still surface as provider errors. Starter snippets for the Apple and later Gemini products:

```swift
import SwiftAgentKitFoundationModels

if #available(iOS 26, macOS 26, *) {
    let onDevice = try AppleFoundationModelsProvider().onDevice()
    let localAnswer = try await generateText(model: onDevice, prompt: "Write a title.")
    print(localAnswer.text)
}
```

```swift
import SwiftAgentKitGemini  // proposed for v2.1

let gemini = GeminiProvider(apiKey: geminiKey).model(geminiModelID)
```

| Adapter | v2.0 contract and protocol decisions |
| --- | --- |
| **OpenAI Responses** | Default OpenAI handle. Map `response.output_text.delta`, item and argument events, terminal outcomes and usage. Distinguish item IDs used to assemble tool arguments from `call_id` used for `function_call_output`. Send `store: false` by default, preserve the original ordered response items and encrypted reasoning context when required for stateless replay, and use `text.format` for strict object output. Map refusals/incomplete responses explicitly. A storage opt-out claim refers only to the API setting, not provider retention policy. [Migration](https://developers.openai.com/api/docs/guides/migrate-to-responses), [tools](https://developers.openai.com/api/docs/guides/function-calling), [structured output](https://developers.openai.com/api/docs/guides/structured-outputs). |
| **OpenAI Chat / OpenAI-compatible** | A separate Chat mapper shared by `openAI.chat(...)` and the custom-base-URL client. Map choice 0, text and tool deltas by index, finish reasons and `[DONE]`; accept the optional final usage-only chunk. Use `response_format.json_schema` only on advertised models. Compatibility defaults to text/stream; tools, structured output, streamed usage and embeddings depend on explicit model/server support. Keep the supplied `/v1` prefix, append the endpoint once, allow no key for local use, enforce HTTPS except explicit opt-in for trusted cleartext hosts (loopback is allowed); never forward credentials to a different redirect origin. Test [Ollama](https://docs.ollama.com/api/openai-compatibility) and [LM Studio](https://lmstudio.ai/docs/developer/openai-compat) against their fixture subsets. `127.0.0.1` is the device running the app; on an iPhone use an app backend or a trusted reachable host. |
| **Anthropic Messages** | Top-level `system`, required `max_tokens`, version and key headers. Map `message_start`, indexed `content_block_*` including `input_json_delta`, cumulative `message_delta` usage, `message_stop` and in-stream errors. Return adjacent, ordered `tool_result` blocks with `tool_use_id` and error flags. Preserve signed thinking blocks for replay when returned. Use `output_config.format` (`json_schema`) and `strict` custom tools on supported models; guard local validation regardless. [Streaming](https://platform.claude.com/docs/en/build-with-claude/streaming), [tools](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls), [structured output](https://platform.claude.com/docs/en/build-with-claude/structured-outputs). |
| **Apple Foundation Models** | Text and guided objects, non-streamed and streamed. `SystemLanguageModel.default.availability` produces an actionable unavailable error even on a supported OS. `LanguageModelSession` uses `respond`/`streamResponse`; Apple's `@Generable` supports guided fields and `PartiallyGenerated` snapshots. Bridge the portable schema through `DynamicGenerationSchema`/`GenerationSchema` and validate `GeneratedContent` before decoding. Rebuild supported text history with public `Transcript` entries, not a role-labeled prompt. Usage is unavailable in v2.0. OS 27 adds session/response usage; adopt it when the provider can keep compiling against the Xcode 26 SDK, since a runtime availability check alone cannot compile an SDK symbol that is absent. Apple owns tool dispatch inside its session; v2.0 rejects SDK tool loops for this provider. Later, use a single registration and Apple `Tool` adapters with `GeneratedContent`, the same validator, and an independent hard tool-call budget. OS 27 `DynamicProfile` offers tool callbacks; neither callbacks nor Apple's internal session loop imply a controllable SDK model-step boundary. [Availability and framework](https://developer.apple.com/documentation/foundationmodels), [tool calling](https://developer.apple.com/documentation/foundationmodels/expanding-generation-with-tool-calling), [OS 27 updates](https://developer.apple.com/documentation/updates/foundationmodels). |
| **Google Gemini** | v2.1. Prefer the GA [Interactions API](https://ai.google.dev/gemini-api/docs/interactions) for a new native adapter. Implement its `step.*` SSE, typed `response_format`, call ID/argument deltas and tool continuation, with stateless replay of ordered thought signature blocks and `store: false`. [GenerateContent](https://ai.google.dev/gemini-api/docs/migrate-to-interactions) uses candidate parts, `streamGenerateContent`, `responseJsonSchema` and per-part signatures whose order matters. Supporting both dialects costs more than a provider factory; add only Interactions until users demonstrate a need for the other. [Function calling](https://ai.google.dev/gemini-api/docs/function-calling), [streaming](https://ai.google.dev/gemini-api/docs/interactions/streaming). |

Same-provider continuation uses an opaque, versioned envelope with provider/model identity and the wire items required for replay, attached to the portable conversation. Keep that payload out of logs and UI. Explicitly persisting it can preserve sensitive provider data and is the application's choice. A caller switching providers exports text-only history intentionally, losing any tool, reasoning and cache continuity. Adapters reject foreign envelopes; no synthetic translation of encrypted or signed state.

### Retries, middleware and telemetry

```swift
import OSLog

let logger = Logger(subsystem: "com.example.research", category: "ai")
let runtime = AIRuntime(
    retry: .exponential(maxRetries: 2),
    timeout: .seconds(60),
    middleware: [.transformRequest { request in
        var request = request
        request.maxOutputTokens = 400
        return request
    }],
    telemetry: { event in
        logger.info("AI \(event.name, privacy: .public), run \(event.runID.uuidString, privacy: .private)")
    }
)
let concise = try await generateText(model: model, prompt: "Define SSE.", runtime: runtime)
```

- Default: two additional attempts on initial retryable model transport failures, `429`, `500`, `502`, `503`, `504`, and provider-specific transient statuses such as Anthropic `529`. Use jitter, cap `Retry-After` by a monotonic deadline, and never retry validation, authentication, cancellation, or a model request after the step has exposed a provider event such as text or tool input start. Application tool closures never participate in retry. Even a pre-output retry can duplicate provider computation or charges; use zero retries when that matters. Native Apple execution does not get HTTP retries.
- One end-to-end deadline includes backoff, transport, structured parsing and tools, plus an optional idle timeout for byte streams (not reset by heartbeats alone). A cancelled consumer or explicit `cancel()` propagates to URLSession and cooperative tools. Stop scheduling new calls on cancellation; an arbitrary non-cooperative tool cannot be forcibly killed or rolled back. Timeouts are classified separately from `CancellationError`; callers can keep partial UI text without treating it as a committed turn.
- Middleware transforms a value request once per step before final validation and can wrap one model invocation through a `@Sendable` `next` operation, exposing start/end for both response modes. The wrapper may produce a valid synthetic response, e.g. a cache hit; it cannot run `next` twice. SDK retry lives below that wrapper and emits attempt events. No arbitrary stream editing in v2.0; middleware must preserve the model event and tool validation contracts.
- Telemetry is off by default and scoped per runtime. A synchronous, lightweight `@Sendable` sink receives redacted run/step/attempt/tool timing, status categories, provider/model identifiers, IDs and known usage. No prompts, keys, raw provider errors, messages or tool arguments/results. An app can bridge the same events to `os.Logger`, swift-log or its OpenTelemetry tracer with start/end correlation. Document the bridge; exporters and tracer ownership stay in the app. Keep payload capture out of v2.0.

### Embeddings and SwiftUI

```swift
let embeddings = openAI.embedding(embeddingModelID)
let saved = try await embedMany(
    model: embeddings, values: ["Swift concurrency", "SwiftUI observation"]
)
let query = try await embed(model: embeddings, value: "Sendable types")
print(saved.embeddings.count, query.embedding.count)
```

Ship OpenAI embeddings in v2.0 because they share transport and need no model loop. The separate `EmbeddingModel` capability returns `[Float]` vectors in input order, plus optional usage and model ID. Batch by documented/caller-configured limits; check ordering/indexes, cardinality and consistent finite dimensions before returning. Batch failure throws, with no partial index write. The compatible client exposes the same API only with explicit embeddings support. No vector store or search engine.

Ship a DocC SwiftUI recipe in v2.0. Move it to an optional `SwiftAgentKitSwiftUI` product only after two app examples justify a shared reducer. The view consumes a presentation model rather than the `ModelMessage` history; a chat row can represent failed/partial streaming state without adding fake model messages.

```swift
import Observation

@MainActor @Observable
final class ChatModel {
    private(set) var conversation = Conversation()
    private(set) var draft = ""
    @ObservationIgnored private var active: TextStream?

    func send(_ text: String, using model: any LanguageModel) async throws {
        guard active == nil else { return }
        draft = ""
        let stream = streamText(model: model, conversation: conversation.appending(.user(text)))
        active = stream
        defer {
            stream.cancel()
            active = nil
        }

        for try await event in stream {
            switch event {
            case .textDelta(let delta): draft += delta
            case .textSnapshot(let text): draft = text
            case .finish(let result):
                conversation = result.conversation
                draft = ""
            default: break
            }
        }
    }

    func stop() { active?.cancel() }
}
```

Keep it in `@State` and bind a view-owned task to `send`; cancel on Stop or disappearance, and render a user-visible error separately from the draft. Do not expose tool payloads in UI by default. The full recipe specifies stable UI row IDs, retry behavior, and coalescing render updates without dropping model deltas.

## Architecture and contracts

| Product / target | Responsibility |
| --- | --- |
| `SwiftAgentKit` | `LanguageModel`, `EmbeddingModel`, `ModelMessage`, `Conversation`, `JSONValue`, `Schema`, `Output<Value>`, validated tools, one runner, stream facade, runtime and registry. Swift/Foundation only. |
| Internal `SwiftAgentKitHTTP` | Injectable `HTTPTransport` with streamed bytes, bounded SSE parser, HTTP retry/auth boundary and redacted errors. One URLSession data delegate adapter, importing `FoundationNetworking` where needed. No Darwin-only `bytes(for:)` assumption. |
| `SwiftAgentKitOpenAI`, `SwiftAgentKitAnthropic`, `SwiftAgentKitFoundationModels` | Provider request encoders, event decoders and capabilities; Apple guarded with `canImport(FoundationModels)` and availability annotations. No provider imports another, and core imports none. `SwiftAgentKitGemini` follows the same boundary later. |
| `SwiftAgentKitTesting` | Scripted model, transport fixtures and deterministic clock/jitter helpers for app and package tests. Dev-only usage; core does not depend on it. |
| `SwiftAgentKitMacros` / macro implementation | Later, opt-in compile-time declarations. No separate validator. |
| `SwiftAgentKitSwiftUI` | Later if useful; Apple-only presentation. Never a transitive dependency of core or providers. |

```swift
public protocol LanguageModel: Sendable {
    var identity: ModelIdentity { get }
    var capabilities: ModelCapabilities { get }
    func generate(_ request: ModelRequest) async throws -> ModelStep
    func stream(_ request: ModelRequest) -> ModelStepStream
}

public protocol EmbeddingModel: Sendable {
    var identity: ModelIdentity { get }
    var batchLimit: Int { get }
    func embed(_ values: [String]) async throws -> EmbeddingBatch
}
```

`ModelRequest` is the result of capability validation and includes portable messages, a scoped continuation, model settings, output intent and **only descriptors** for tools. `ModelStep` includes ordered text/tool parts, a step finish, usage, and opaque continuation material. `ModelStepStream` is a normalized single-consumer `AsyncSequence`; its terminal step contains the authoritative part order and data. Do not fake a streaming method by returning non-streamed output in one chunk. The runner has one step/validation/tool state machine; adapters can use true single-response transport for `generate`. `ModelMessage` is a role and ordered parts (`text`, tool call, tool result); instructions are separate. Avoid `Any`, `@preconcurrency` workarounds and unchecked public `Sendable` conformances. Keep mutable run/transport state scoped to one stream, guarded by actor isolation or a small synchronized transport boundary.

**Stream lifecycle.** `TextStream` and typed object streams are cold single-consumer sequences; first iteration starts work, a second iterator fails explicitly, and no result accessor runs a second request. Core has bounded demand between the run and consumer. Delegate-driven network input can use `AsyncThrowingStream` as a byte bridge with explicit capacity, a maximum byte/frame size and a yield-drop check; on overflow, cancel and throw rather than losing bytes. Own the producer task and use `onTermination`, task cancellation, and an explicit cancellation handle. `break` alone is not the cleanup API: scope the handle with `defer` or cancel explicitly when ending iteration early. Parse SSE framing across network packet boundaries (including UTF-8 splits, CRLF, multiline `data`, comments and provider error events), and distinguish explicit terminal markers from EOF on a broken stream. Ollama/LM Studio quirks belong in the compatible adapter and require fixtures.

**Errors.** A public, inspectable `AIError` with stable kinds for configuration/capability, provider status/auth/quota, transport, timeout phase, malformed protocol, schema/decoding, refusal/incomplete object, and stream capacity. Include provider/model, safe request ID and JSON Pointer issues where known; keep raw payloads out of default descriptions. Retain `CancellationError` for caller cancellation. Normal run stops (including configured limits) are results with usage, accepted tool outcomes and pending proposals. Tool-level failure is a typed outcome, with an application-facing code and a minimal model-facing error. Nothing is silently retried with a different endpoint, downgraded to prompt-only JSON, or persisted behind the caller's back.

### What v1 teaches us

| Evidence on `main` | v2 requirement |
| --- | --- |
| [README features](../README.md#features), [README security](../README.md#security), and [Tool.swift](../Sources/SwiftAgentKit/Core/Tool.swift) say tool inputs receive schema validation. [Agent.swift:123–139](../Sources/SwiftAgentKit/Core/Agent.swift#L123) dispatches directly, silently skips unknown tools and sends raw localized errors. [Apple's bridge](../Sources/SwiftAgentKit/Providers/FoundationModelsToolAdapter.swift#L166) also calls the closure directly. `testToolExecutionInvalidInput` tests a tool, not the SDK gate. | Run the same validator/decoder before every supported SDK dispatch. Spy test must prove constraint failures never invoke the closure even when the DTO decodes. Guarantee schema validation, not injection prevention. No Apple tool capability advertised until its bridge passes the same test. |
| [Agent.swift:62–94](../Sources/SwiftAgentKit/Core/Agent.swift#L62) and [AgentStreamingTests](../Tests/SwiftAgentKitTests/AgentStreamingTests.swift#L62) deliberately collapse a tool-enabled turn into one completing chunk. Text streaming owns an unstructured task without an explicit cancel handle. | True incremental text and argument events with tools enabled; one runner, authoritative finish, cancellation and early-break tests. |
| [OpenAI v1](../Sources/SwiftAgentKit/Providers/OpenAIProvider.swift#L129) can fall back from schema output; [Anthropic v1](../Sources/SwiftAgentKit/Providers/AnthropicProvider.swift#L131) prompts for JSON instead of using a native format. [Apple v1](../Sources/SwiftAgentKit/Providers/FoundationModelsToolAdapter.swift#L93) double-registers tools, flattens history and defaults unrecognized schema types to `String`. | Explicit capabilities and native schema enforcement where supported, followed by the same local checks. Structured history; no silent fallback. |
| [AgentContext](../Sources/SwiftAgentKit/Core/AgentContext.swift) discards store save failures and uses an unchecked sendable in-memory store. [CI](../.github/workflows/ci.yml) is macOS-only and forwards optional paid keys; [WeatherTool tests](../Tests/SwiftAgentKitTests/AgentTests.swift#L172) depend on the network. | Value history and caller-owned persistence. A CI run cannot use real credentials; mock or retire network-dependent examples. |

## Test, publish and migrate

- **Core tests:** scripted `LanguageModel`, closure spies, fake monotonic time and deterministic jitter. Cover schema mismatches that `Decodable` alone accepts, unknown tools, refusal, ordering of parallel proposals, malformed/repeated call IDs, no dispatch from partial data or at the last step, budget stops, tool exceptions, cancellation during read/backoff/tool, slow consumers and early exit, final usage parity, duplicate JSON keys, structured UTF-8 boundaries, and malformed or truncated output. Share the same conformance suite across provider targets.
- **Providers:** checked-in, hand-authored and sanitized recorded HTTP/SSE fixtures; request golden files for headers/body, remapped reasoning/tool IDs, provider dialects, terminal markers and errors after HTTP 200. A local loopback server verifies incremental delivery and socket cancellation on macOS and Linux; no internet needed after dependency resolution. Apple tests schema lowering, transcript conversion and snapshot folding via fixtures; an on-device smoke suite is opt-in on a supported Mac/device. Mac and simulator compilation alone do not verify inference.
- **CI:** standard public GitHub-hosted runners; pinned Xcode 26, Xcode 27 and Ubuntu 24.04 Swift 6.2/6.4 lanes. Build/test on macOS and Linux; compile iOS simulator consumers with the minimum and current Xcode, including the availability boundary and import examples. Build DocC and type-check examples on macOS; compiler isolation warnings fail the gates. No secrets or paid calls, including forks, and a fixture guard rejects non-loopback test network requests. Live suites are separate, require explicit `SWIFT_AGENT_KIT_LIVE=1` and target selection, never run on PRs and never log credentials. Cloud smoke tests may cost money and are unnecessary to build, test or release. Ollama/LM Studio and eligible Apple hardware can be used for free local smoke tests without setup in CI. [GitHub runner pricing/support](https://docs.github.com/actions/using-jobs/choosing-the-runner-for-a-job).
- **Docs:** README is quick start plus capability matrix; DocC owns tutorials, public semantics, support/availability, migration and providers. Compile the tutorial samples against fixtures as part of the build and link to them rather than duplicating implementation guidance in the [existing docs site](./README.md). Publish static DocC on GitHub Pages; preserve existing v1 doc links during migration. Before GA, review every public feature claim against the matrix and its matching tests.
- **Versioning:** repo has no published tags at the baseline although the README advertises `from: "1.0.0"`. Record the last v1 revision in the migration guide, publish a v1 tag only after checking that it represents the intended supported release, and use `2.0.0-beta.1` before `2.0.0`. No v1 compatibility shims in the v2 runtime. Model options, finish reasons and the provider SPI are documented separately; changing the stable public API or the conformance contract requires a major version. Keep internal wires/fixtures independent of package SemVer and version any persisted conversation/envelope format.
- **Migration:** `Agent(provider:…, tools:…, instructions:…)` becomes `ToolLoopAgent(model:…, tools:…, instructions:…)`; `respond(to:)` becomes `generate(prompt:)` or the free function, and `streamResponse` becomes `stream(prompt:)` with normalized events. Replace `[String: SwiftyJSON.JSON]` with a `Codable & Sendable` input and `Schema`; change provider `generateObject` calls to `generateText(output:)`. `maxIterationsExceeded` becomes a finish reason with steps, accepted outcomes and pending calls. Replace `ContextStore` with explicit load/save; map persisted v1 role messages, complete tool/call pairs and IDs to v2 history, and surface orphaned IDs for the app to resolve before replay. No equivalent exists yet for Apple tool loops: stay on a v1 revision for that path or use a v2 cloud/compatible model for the bounded loop. Move sample math/weather tools to tutorials as appropriate; the package has no production weather dependency.

## Scope, effort and trade-offs

Estimates are focused engineer-days for one maintainer, including tests, docs and review; they exclude elapsed waiting for review or a device.

| Tier | Scope | Effort |
| --- | --- | --- |
| **v2.0 / release** | Core model/reducer, streams and policy (5–7d); schemas, tools and bounded loop (5–7d); OpenAI Responses + Chat/compatible and Anthropic, including fixtures (7–10d); Apple text/guided objects and availability (3–4d); embeddings, aliases, middleware/sink and SwiftUI recipe (3–4d); migration, DocC and CI (3–4d). | **26–36 days** |
| **v2.1+ / additive** | Native Gemini Interactions (4–6d); optional schema macro and diagnostics (4–6d); Apple SDK tool bridge with its own budgets/events (4–7d); typed final objects in a tool run and opt-in tool concurrency (3–5d); reusable chat reducer or first-party telemetry adapter if used by two examples (2–4d). | **17–28 additional days** |
| **Out** | Hosted job state, queues, workflow resume, cross-provider failover, multitenant key protection, remote tool discovery, RAG/vector storage, model training, realtime voice/video/image, cross-language wire compatibility, full provider API parity. | No effort allocated. |

**Why Swift?** For one provider and one call, a direct HTTP client or vendor SDK is cheaper. For a TypeScript-only product, use Vercel AI SDK itself. Swift pays off where apps share data models with their inference code or ship on-device: a tool's `Codable` input is visible at compile time, a consuming task owns cancellation, and UI state stays on the main actor. A typed provider boundary contains wire differences without bleeding dynamic payloads into app code. Make the core portable so Swift servers can keep cloud keys and mobile apps can use the same DTOs and UI-facing contract. Manual schemas buy a small, clear dependency graph for the first release; the macro earns its build cost only by removing duplicated type declarations cleanly. A checked subset avoids the maintenance cost of pretending every provider implements the same JSON Schema dialect.

**Before implementation:** spike one streaming tool round trip and one structured stream through the common model contract with fixtures on macOS and Linux; type-check the Apple transcript/guided bridge against both SDK generations; measure a consumer's cold build and compare the three example flows with the two Swift ports. If Linux streaming can't pass the lifetime and byte-boundary tests, keep it experimental until it can. If Apple cannot represent a schema or replay a message role faithfully, document the exact limitation and reject it.

**Decisions for Nandan:** Is Apple tool calling required at `2.0.0`, even with a separate native budget and a longer schedule? Is a first-release runtime schema plus a later optional macro the right DX/build-time balance? Is Linux a GA support target, given that it puts cross-platform streaming on the release path?