# Tools and agents

Define typed tools, let a model call them through a bounded loop, and stream every step
without provider-specific event casts.

## Define a tool

A tool pairs a typed `Codable` input with a closed ``Schema`` describing the JSON object the
model must produce. The closure runs only after raw JSON arguments pass schema validation and
decode into the input type.

```swift
import SwiftAgentKit

struct AirportInput: Codable, Sendable {
    let code: String
}

struct Airport: Codable, Sendable {
    let city: String
}

let airport = tool(
    "lookup_airport",
    description: "Look up the city for SFO or JFK.",
    input: AirportInput.self,
    schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
) { input, _ in
    Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
}
```

Duplicate tool names fail when an agent is created. Schema checking is shape validation, not
permission or injection prevention: your closure owns authorization, idempotency and side
effect safety. Tools can carry descriptions on their input schema; `@Schema` reads type and
property doc comments into them automatically.

The same `tools:` argument works with every provider. Model handles with native tool calling,
such as Apple Foundation Models, bridge the tools internally; their model session executes
tool calls within one SDK step and bounds them with the provider's native tool budget.

## Run an agent

```swift
let agent = try ToolLoopAgent(
    model: model,
    tools: [airport],
    stopWhen: .stepCount(4)
)
let reply = try await agent.generate(prompt: "Which city does SFO serve?")
print(reply.text)
```

`ToolLoopAgent` is a thin wrapper that binds a model, tools, instructions, stop conditions and
runtime. The free functions accept the same parameters:

```swift
let reply = try await generateText(
    model: model,
    prompt: "Which city does SFO serve?",
    tools: [airport],
    stopWhen: .stepCount(4)
)
```

## Stream a tool run

```swift
let run = agent.stream(prompt: "Which city does SFO serve?")
defer { run.cancel() }

for try await event in run {
    switch event {
    case .stepStarted(let number):
        print("Step \(number)")
    case .toolCall(let call):
        print("Requested:", call.name)
    case .toolResult(let result):
        print("Tool completed:", result.callID, "failed:", result.isError)
    case .textDelta(let text):
        print(text, terminator: "")
    case .finish(let result):
        print(result.finishReason, result.usage)
    default:
        break
    }
}
```

Events arrive in model order: `.stepStarted`, text deltas or snapshots, optional
`.toolInputStarted` and `.toolInputDelta` fragments, complete `.toolCall` proposals,
`.toolResult` outcomes, `.stepFinished` and finally `.finish(result)`. Argument fragments
never trigger side effects; a tool runs only after its complete call passes validation.

In a tool loop, text events reset at each `.stepStarted`. `result.text` is the final step's
text, while `result.steps` retains earlier step text, tool calls and outcomes.

## Budgets and stop conditions

Every run has a hard default budget of eight model steps and 16 tool proposals, including
rejected inputs. Tighten the step limit with `.stepCount(_:)` (values outside `1...8` are
rejected), combine conditions with `.any([…])`, or supply a pure `@Sendable` predicate:

```swift
let agent = try ToolLoopAgent(
    model: model,
    tools: [airport],
    stopWhen: .any([
        .stepCount(6),
        .custom { snapshot in snapshot.totalToolProposals >= 3 },
    ])
)
```

Stop conditions are evaluated after a full step arrives before any dispatch, and again after
a completed tool batch before another model request. When a budget or stop condition ends the
run, the result is still a success with a finish reason such as `.stepLimit`, `.toolLimit` or
`.stopCondition`, and `pendingToolCalls` lists proposals that were not executed.

## Tool outcomes and failures

Tools run sequentially in model order. Each accepted call produces exactly one ``ToolResult``
and the next model request includes one outcome per call in the completed batch. Unknown tool
names, schema or decode failures, closure errors and encoding or size problems become typed
``ToolOutcome/failure(_:)`` outcomes with a minimal redacted message; invalid input never
reaches the closure. Cancellation and deadlines end the run instead of becoming tool results.

A tool closure may run at most once per accepted call within a run. The SDK does not
deduplicate retries by a caller, new calls with different IDs, or side effects that escaped
before cancellation. Keep tool closures idempotent when retries matter, and use the
``ToolContext`` (`runID`, `step`, `callID`) to enforce an application idempotency policy.

## Runtime policies

```swift
let runtime = AIRuntime(
    retry: .exponential(maxRetries: 2),
    timeout: .seconds(60)
)
let reply = try await agent.generate(prompt: "Which city does SFO serve?")
```

The default retry policy makes two additional attempts on retryable transport failures and
transient HTTP statuses such as `429`, `500`, `502`, `503`, `504` and Anthropic `529`. It never
retries validation failures, authentication failures, cancellation, or a request after the
model has started exposing output. Tool closures never participate in retry. The timeout is
one end-to-end deadline covering backoff, transport, tools and stream consumption.

See <doc:Providers> for provider handles and limits, and <doc:StreamingInSwiftUI> for showing
tool activity in a SwiftUI chat.
