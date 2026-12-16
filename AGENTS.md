# Agents working on SwiftAgentKit

SwiftAgentKit 2.0 is a from-scratch rewrite. Read `docs/v2-design.md` before design changes. Keep one canonical implementation per concern and do not add v1 compatibility shims, fallbacks or legacy API.

## Build and test

```sh
swift build
swift test
swift build --package-path Examples
```

- The package targets Swift 6.2+ in Swift 6 language mode. Builds and tests must have zero warnings and every test passing.
- On Linux only Foundation-based products exist (`SwiftAgentKit`, `SwiftAgentKitOpenAI`, `SwiftAgentKitAnthropic`, `SwiftAgentKitMacros`, `SwiftAgentKitTesting`); `Package.swift` adds Apple/UI targets conditionally. Import `FoundationNetworking` under `#if canImport(FoundationNetworking)` when using URLSession/URLProtocol in tests. The macOS/Linux CI lanes run the same `swift build --build-tests` and `swift test`.
- `README.md` Swift blocks are mirrored in `Tests/SwiftAgentKitSnippetsTests`. Update the snippets test when README examples change; it must compile on every platform.
- Provider test fixtures live in each test target's `Fixtures/` directory and are declared as resources in `Package.swift`. Do not add unhandled fixture files.
- `@Schema` expansion output is asserted verbatim in `Tests/SwiftAgentKitMacrosTests`; update those expectations when the generated schema changes.

## Rules

- Tests are offline only: mocks, scripted models, injected transports, URLProtocol/recorded HTTP fixtures and macro expansion tests. No API keys, no live calls, no network in tests. Live on-device Apple tests are opt-in behind `SWIFT_AGENT_KIT_APPLE_LIVE=1`.
- Verify provider/external APIs (OpenAI, Anthropic, Apple FoundationModels) against current documentation before changing provider encoders/decoders or lowering. Lower schemas only where a provider can express the requested guarantee and fail before transport with the keyword and path when it cannot.
- Public API requires DocC comments. Core has no provider imports; providers do not import each other; `SwiftAgentKitTesting` is dev-only.
- Respect the stream lifecycle: cold single-consumer streams, exactly one `.finish` on success, cancellation propagates, no dropped bytes. Every tool call validates raw JSON against the schema before decoding or executing the closure.
- Dates in schemas and Codable payloads are ISO-8601 strings (`.iso8601` decoders), not numeric timestamps. Schema descriptions use `Schema.describe(_:)` and doc comments.
- Keep changes small and focused. Never log or commit secrets, never include raw provider payloads or tool arguments in error descriptions or telemetry.
