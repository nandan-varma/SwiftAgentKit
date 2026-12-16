# SwiftAgentKit examples

Runnable command-line examples. Each provider example reads its API key and model ID from the
environment and fails loudly when one is missing. Nothing here is used by the library or its
tests.

## Offline example (no keys)

```sh
swift run --package-path Examples BasicExample
```

Runs text generation, streaming, a streamed tool loop and structured output against the
scripted `MockLanguageModel`.

## OpenAI Responses

```sh
export OPENAI_API_KEY=...
export OPENAI_MODEL=gpt-4.1
swift run --package-path Examples OpenAIExample
```

## Anthropic Messages

```sh
export ANTHROPIC_API_KEY=...
export ANTHROPIC_MODEL=claude-sonnet-4-5
swift run --package-path Examples AnthropicExample
```

## OpenAI-compatible server (Ollama, LM Studio)

```sh
export OPENAI_COMPAT_BASE_URL=http://127.0.0.1:11434/v1   # Ollama; LM Studio: http://127.0.0.1:1234/v1
export OPENAI_COMPAT_MODEL=llama3.2
swift run --package-path Examples OpenAICompatibleExample
```

`OPENAI_COMPAT_API_KEY` is optional. Compatible servers advertise streaming text only by
default; opt into tools or structured output with `OpenAICompatibleCapabilities(tools: true,
structuredOutput: true)` when the server supports them.

## Apple Foundation Models

Requires macOS 26 or later with Apple Intelligence available. No key or environment variable is
needed.

```sh
swift run --package-path Examples AppleExample
```

The airport tool is registered natively with `onDevice(tools:)` and runs inside Apple's
`LanguageModelSession`.
