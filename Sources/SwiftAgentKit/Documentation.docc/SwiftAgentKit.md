# ``SwiftAgentKit``

One short, provider-independent path from prompt to text, typed data or a bounded tool run.

@Metadata {
    @DisplayName("SwiftAgentKit")
    @TitleHeading("Documentation")
}

## Overview

SwiftAgentKit is a stateless generation and streaming SDK for Swift. Model handles from
different providers share one contract, so the same call sites work across OpenAI, Anthropic,
OpenAI-compatible local servers and Apple Foundation Models. Unsupported combinations fail
explicitly before any transport call; nothing is silently downgraded or retried against a
different endpoint.

The SDK does not save or mutate your history. Every run returns a portable
``Conversation`` that you can store, continue with the same model, or convert with
``Conversation/portable`` when switching providers.

Start with <doc:GettingStarted>, then read the guide for the feature you need.

## Topics

### Start here

- <doc:GettingStarted>
- <doc:ToolsAndAgents>
- <doc:StructuredOutput>
- <doc:Providers>
- <doc:StreamingInSwiftUI>

### Models and requests

- ``LanguageModel``
- ``NativeToolCallingModel``
- ``ModelIdentity``
- ``ModelCapabilities``
- ``ModelRequest``
- ``ModelStep``
- ``ModelStepPart``
- ``ModelStepStream``
- ``ModelStreamEvent``
- ``OutputIntent``
- ``FinishReason``
- ``TokenUsage``

### Generation and streaming

- ``GenerationResult``
- ``StepResult``
- ``StreamEvent``
- ``OutputStream``
- ``TextStream``

### Messages and conversations

- ``ModelMessage``
- ``MessageRole``
- ``ContentPart``
- ``Conversation``
- ``ModelContinuation``
- ``ToolCall``
- ``ToolResult``

### Structured output and schemas

- ``Output``
- ``OutputSpec``
- ``Schema``
- ``SchemaProperty``
- ``SchemaFormat``
- ``AISchemaRepresentable``
- ``JSONValue``
- ``ValidationIssue``

### Tools and agents

- ``Tool``
- ``ToolDescriptor``
- ``ToolContext``
- ``ToolOutcome``
- ``ToolFailure``
- ``ToolFailureCode``
- ``ToolLoopAgent``
- ``StopCondition``
- ``RunSnapshot``

### Embeddings

- ``EmbeddingModel``
- ``EmbeddingBatch``
- ``EmbeddingResult``

### Runtime, retries and telemetry

- ``AIRuntime``
- ``RetryPolicy``
- ``Middleware``
- ``TelemetryEvent``
- ``TelemetrySink``
- ``TimeoutPhase``

### Registries and errors

- ``ModelRegistry``
- ``AIError``
