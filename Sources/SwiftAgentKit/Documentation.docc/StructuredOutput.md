# Structured output

Request a validated `Codable` value from a model that supports native schema-constrained
generation. The SDK always parses the final JSON, validates it against the same
``Schema`` locally and only then decodes your type.

## Generate a typed object

```swift
import SwiftAgentKit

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

let result = try await generateText(
    model: model,
    prompt: "Make a short pancake recipe.",
    output: recipeOutput
)
print(result.output.title)
print(result.output.ingredients)
```

`Output.object(_:name:schema:)` is SwiftAgentKit's equivalent of `generateObject` in other
SDKs. The model handle must advertise native structured output; otherwise the run fails
before any transport call with `AIError.Kind.unsupportedCapability`. There is no prompt-only
JSON fallback.

`Output.array(_:name:elementSchema:)` decodes a top-level array and
`Output.enumeration(_:name:cases:)` decodes a string enumeration:

```swift
enum Sentiment: String, Codable, Sendable {
    case positive, neutral, negative
}

let sentiment = Output.enumeration(
    Sentiment.self,
    name: "sentiment",
    cases: ["positive", "neutral", "negative"]
)
```

## Derive the schema with the @Schema macro

Add the `SwiftAgentKitMacros` product and annotate a concrete `Codable` struct or a
`String`-backed enum with `@Schema`. The macro adds conformance to `AISchemaRepresentable`
and generates `aiSchema` from the stored properties and literal `CodingKeys`, using the same
``Schema`` builder and validator as handwritten declarations.

```swift
import SwiftAgentKit
import SwiftAgentKitMacros

@Schema
struct Book: Codable, Sendable {
    let title: String
    let chapters: [String]
    let subtitle: String?
}

let bookOutput = Output.object(Book.self, name: "book", schema: Book.aiSchema)
```

Descriptions can also be added by hand to any schema, for example
`.string().describe("The book title.")`. Providers that support schema descriptions
(OpenAI, Anthropic and Apple guided generation) receive them, while local validation ignores
them.

Supported field types are `String`, `URL`, `UUID`, `Bool`, the fixed-width integers,
`Double`, `Float`, `Date`, arrays, optionals and nested types that also conform to
`AISchemaRepresentable`. `Date` maps to an ISO-8601 string schema with
`SchemaFormat/dateTime` (`"format": "date-time"`); SwiftAgentKit decodes structured output
and tool inputs with `JSONDecoder.DateDecodingStrategy/iso8601`, and tool outputs encode
dates as ISO-8601 strings. Doc comments on the type and its stored properties become schema
descriptions via `Schema/describe(_:)`: An optional property becomes a `SchemaProperty.optional` field
that permits absence or `null`; a default value never changes requiredness. Generics,
recursion, custom `Codable` implementations, dictionaries, sets, tuples, functions and
implicitly unwrapped optionals are rejected with a compiler diagnostic. Declare the schema
manually with the builders below when you need a shape the macro does not cover.

## Stream partial snapshots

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
        print(snapshot) // replaceable preview of complete fields seen so far
    case .finish(let result):
        print(result.output.title) // validated, decoded Recipe
    default:
        break
    }
}
```

A `.partial(JSONValue)` snapshot is replaceable, may omit required keys and contains only
complete JSON values for top-level fields seen so far. There is no guarantee of a partial
event for tiny outputs. Snapshots are never used as the final value: the terminal
`.finish` event always validates and decodes the provider's terminal payload or complete
buffered bytes, never a repaired preview.

## What is supported

```Schema`` is a closed algebraic value covering a documented JSON Schema subset:

- Closed objects with named fields marked `.required(…)` or `.optional(…)`.
- Arrays with an element schema and optional item-count bounds.
- Strings with an allowed-value list, optional length bounds and the `date-time` format.
- Booleans, finite numbers and exact integers with optional inclusive bounds.
- Nullable nodes with `.nullable(_:)`.
- Descriptions attached with `.describe(_:)` as metadata.

There are no implicit conversions, no coercion, no arbitrary pattern constraints, no
arbitrary unions and no `$ref` resolution. Objects reject undeclared properties. Duplicate JSON keys,
non-finite numbers and documents beyond the parsing limits are rejected. Validation issues
carry a JSON Pointer and a data-free reason code.

Provider adapters lower this schema only where they can express the requested guarantee,
including their own strict-mode limitations. Unsupported combinations fail before calling
the model and report the keyword and path. Because some provider tool schemas are advisory,
the local validation gate is always applied.

## Distinct failure outcomes

Every failure is an ``AIError`` with a stable kind you can branch on:

| Outcome | `AIError.Kind` |
| --- | --- |
| The model refused the request | `.refusal` |
| A content filter blocked the output | `.refusal` |
| Output hit the token limit or was incomplete | `.incompleteObject` |
| Final text was not valid JSON | `.invalidJSON` |
| JSON did not satisfy the schema | `.schema` with `path` and `issues` |
| JSON was valid but did not decode into the Swift type | `.decoding` |
| Model or provider cannot express the schema | `.unsupportedCapability` |

Combining tools with typed structured output in one request is not supported in v2.0 and
is rejected with `.unsupportedCapability`. Tool loops and typed final output can be used in
separate requests.
