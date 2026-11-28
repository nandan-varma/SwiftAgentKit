# SwiftAgentKit

## Commands

```bash
swift build
swift test
swift test --filter AnthropicProviderRequestShapeTests   # one suite
swift test --filter testHeaderUsesRawAPIKey              # one test
swift package generate-documentation                     # DocC catalog
```

Requires macOS 26+/Xcode 26+ (hard requirement of the real `FoundationModels` framework used by `FoundationProvider`).

## Tests

- `*RequestShapeTests` are offline (mocked `URLSession`, `Tests/SwiftAgentKitTests/MockURLProtocol.swift`); catch provider protocol bugs there. The bare `AnthropicProviderTests`/`OpenAIProviderTests` are live.
- Live tests self-skip via `XCTSkip` unless `.env.local` (copy `.env.local.example`) sets `OPENAI_API_KEY`/`ANTHROPIC_API_KEY`.
- `FoundationProviderTests` use the on-device model and self-skip without Apple Intelligence.
- `WeatherTool` tests hit the real keyless Open-Meteo API.

## Gotchas

- `Agent` is an actor: callers need `await` even on `streamResponse`. Both `respond(to:)` and `streamResponse(to:)` go through `resolveTurn` in `Sources/SwiftAgentKit/Core/Agent.swift`.
- `LLMResponse` reports tool use on two separate channels: `toolCalls` (the `Agent` loop executes them: OpenAI, Anthropic) and `executedToolResults` (provider already ran them: `FoundationProvider`; `resolveTurn` returns immediately when set). Check both.
- Anthropic: `system` is a top-level request field, not a message; tool round-trips need `tool_use`/`tool_result` content blocks (`AnthropicContentBlock`, `splitForAnthropic` in `AnthropicProvider.swift`).
- `FoundationProvider` creates a fresh `LanguageModelSession` per call and flattens history into prompt text (`FoundationModelsBridge.renderPrompt`); deliberate, not a bug. `FoundationModelsToolAdapter.swift` is wholly under `#if canImport(FoundationModels)`.
- Tools must be registered twice for Foundation: in `Agent(tools:)` and in `FoundationProvider(tools:)`. If the lists diverge, a tool silently becomes uncallable.
- `JSONSchema` (swift-json-schema) has internal case storage, so it can't be switched on. Use `JSONSchema.asJSON()` from `Sources/SwiftAgentKit/Core/JSONSchema+RawJSON.swift` (encode, then SwiftyJSON).
- `MathTool` uses the hand-written `MathExpressionEvaluator`, not `NSExpression`, which raises uncatchable ObjC exceptions on malformed input.
- Each domain gets its own public `Error` enum in `Sources/SwiftAgentKit/Core/Errors.swift` (`AgentError`, `OpenAIError`, ...). Follow that for new code.

## Docs

- `docs/` is a separate Next.js + Fumadocs site (Vercel, root directory `docs`), unrelated to SwiftPM: `cd docs && npm install && npm run dev` (or `npm run build`).
- Content is `docs/content/docs/**/*.mdx`; sidebar order comes from the nearest `meta.json` `"pages"`.
- Keep the docs site and the DocC catalog (`Sources/SwiftAgentKit/Documentation.docc/`) in sync when public API changes.
