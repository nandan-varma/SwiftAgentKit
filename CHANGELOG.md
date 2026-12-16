# Changelog

## 2.0.0

SwiftAgentKit 2.0 is a from-scratch rewrite built around one portable model contract. It replaces the v1 `Agent`, `ContextStore` and provider-specific request types; there are no compatibility shims.

### Highlights

- **One model contract.** `LanguageModel` handles for OpenAI Responses, OpenAI Chat, OpenAI-compatible servers (Ollama, LM Studio), Anthropic Messages and Apple Foundation Models share `generateText`, `streamText`, `Output` and `ToolLoopAgent`.
- **Text and real streaming.** `generateText` returns text with finish reason, usage, steps and portable conversation. `streamText` returns a cold single-consumer `AsyncSequence` of normalized events ending in exactly one `.finish`; cancellation, early break and slow-consumer overflow are explicit.
- **Native structured output.** `Output.object`, `Output.array` and `Output.enumeration` lower the portable `Schema` to each provider's native format, then always parse, validate and decode locally. `streamText(output:)` emits replaceable `.partial(JSONValue)` snapshots plus a validated final value.
- **Typed tools and bounded agent loops.** `tool(_:description:input:schema:execute:)` validates raw JSON and decodes typed input before the closure runs. `ToolLoopAgent` defaults to a hard budget of eight model steps and 16 tool proposals, supports `stopWhen: .stepCount(_:)`, `.any([…])` and custom predicates, executes batches sequentially in model order, and returns typed redacted failures.
- **Schema descriptions and dates.** `Schema.describe(_:)` attaches natural-language descriptions, `@Schema` reads type and property doc comments into them, and OpenAI, Anthropic and Apple lowering carry descriptions to the model. `Date` lowers to an ISO-8601 string schema with `"format": "date-time"`; structured output and tool input decoding use `JSONDecoder.DateDecodingStrategy.iso8601`, and tool outputs encode dates as ISO-8601 strings.
- **`@Schema` macro.** `SwiftAgentKitMacros` derives `AISchemaRepresentable.aiSchema` for concrete `Codable` structs and `String`-backed enums, including nested conforming types, arrays, optionals and literal `CodingKeys`, with compiler diagnostics for unsupported shapes.
- **Apple Foundation Models tools.** Tools passed to `generateText`, `streamText` or `ToolLoopAgent` are bridged to Foundation Models' native `Tool` protocol inside `LanguageModelSession` under the hood. Every call still passes the core schema validation gate, and `onDevice(maxToolCalls:)` bounds native calls (default 16).
- **Embeddings.** `EmbeddingModel`, `embed(model:value:)` and `embedMany(model:values:)` support OpenAI embeddings with batching, ordering and dimension validation.
- **Runtime controls.** `AIRuntime` provides jittered exponential retries for transient failures, one end-to-end deadline, optional stream idle timeout, request-transform and invocation-wrapper middleware, and an opt-in redacted telemetry sink.
- **Model registry.** `ModelRegistry` maps app-chosen aliases to immutable model handles with explicit configuration errors for unknown aliases.
- **SwiftUI chat.** `SwiftAgentKitUI` provides `ChatModel`, `ChatRow` and `ChatView` with stable row IDs, coalesced render updates, cancellation and retry without polluting model history.
- **Linux support.** Core, OpenAI, Anthropic, macros and testing products build and test on Linux with Foundation and FoundationNetworking. Apple and SwiftUI targets are Apple-only.
- **Offline verification.** The test suite uses mocks, checked-in fixtures and macro expansion tests only; no API keys or live calls are required.

### Breaking changes from v1

- `Agent(provider:tools:instructions:)` is replaced by `ToolLoopAgent(model:tools:instructions:stopWhen:runtime:)`.
- `respond(to:)` becomes `generateText(model:prompt:)` or `agent.generate(prompt:)`; streaming is `streamText` / `agent.stream` with normalized `StreamEvent` values instead of provider event casts.
- Provider `generateObject` calls become `generateText(model:prompt:output:)`.
- Tool inputs use typed `Codable & Sendable` values and `Schema` instead of dynamic `[String: SwiftyJSON.JSON]`.
- `ContextStore` and implicit history mutation are removed; callers own `Conversation` persistence and pass `conversation:` explicitly.
- `maxIterationsExceeded` is replaced by `FinishReason` values such as `.stepLimit` and `.toolLimit` with `pendingToolCalls`.
- The v1 weather/math example tools and Next.js docs site were removed from the package; runnable examples live in `Examples/` and API docs live in DocC.
- `FoundationProvider` is replaced by `SwiftAgentKitApple` / `AppleFoundationModelsProvider`.
- Swift 6.2+ and Swift 6 language mode are required.
