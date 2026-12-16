import Foundation
import SwiftAgentKit

/// An error raised by an example's environment or fixture configuration.
public struct ExampleError: Error, CustomStringConvertible, LocalizedError {
    /// Human-readable description of the problem and how to fix it.
    public let description: String

    /// Creates an example error with a description.
    public init(_ description: String) {
        self.description = description
    }

    /// A localized description equal to `description`.
    public var errorDescription: String? {
        description
    }
}

/// Reads a required environment variable, failing loudly with a helpful message when absent.
///
/// - Parameter name: Environment variable name.
/// - Returns: The trimmed, non-empty value.
/// - Throws: `ExampleError` when the variable is missing or blank.
public func requiredEnvironment(_ name: String) throws -> String {
    guard let raw = ProcessInfo.processInfo.environment[name] else {
        throw ExampleError("Missing required environment variable \(name). Export it before running this example.")
    }
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else {
        throw ExampleError("Environment variable \(name) is empty.")
    }
    return value
}

/// Reads an optional environment variable, returning `nil` when absent or blank.
///
/// - Parameter name: Environment variable name.
/// - Returns: The trimmed value, or `nil`.
public func optionalEnvironment(_ name: String) -> String? {
    guard let raw = ProcessInfo.processInfo.environment[name] else { return nil }
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? nil : value
}

/// Input for the `lookup_airport` example tool.
public struct AirportInput: Codable, Sendable {
    /// Three-letter airport code. The example accepts `SFO` and `JFK`.
    public let code: String

    /// Creates an airport lookup input.
    public init(code: String) {
        self.code = code
    }
}

/// Output of the `lookup_airport` example tool.
public struct Airport: Codable, Sendable {
    /// City served by the airport.
    public let city: String

    /// Creates an airport result.
    public init(city: String) {
        self.city = city
    }
}

/// A validated tool that maps `SFO` and `JFK` to their cities.
public let airportTool: Tool = tool(
    "lookup_airport",
    description: "Look up the city for SFO or JFK.",
    input: AirportInput.self,
    schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
) { input, _ in
    Airport(city: input.code == "SFO" ? "San Francisco" : "New York")
}

/// A recipe produced by the structured-output demo.
public struct Recipe: Codable, Sendable {
    /// Recipe title.
    public let title: String
    /// Ingredient list.
    public let ingredients: [String]

    /// Creates a recipe.
    public init(title: String, ingredients: [String]) {
        self.title = title
        self.ingredients = ingredients
    }
}

/// A schema-constrained recipe output.
public let recipeOutput: Output.Object<Recipe> = Output.object(
    Recipe.self,
    name: "recipe",
    schema: .object([
        "title": .required(.string()),
        "ingredients": .required(.array(of: .string())),
    ])
)

/// Runs the text and streaming demos against a model handle.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - providerName: Display label for the example output.
/// - Throws: `AIError` or `CancellationError` from the SDK.
public func runTextDemo(model: any LanguageModel, providerName: String) async throws {
    print("== \(providerName): \(model.identity.providerID)/\(model.identity.modelID) ==")

    print("\n-- generateText --")
    let answer = try await generateText(
        model: model,
        prompt: "Summarize why the sky is blue in two sentences."
    )
    print(answer.text)
    print("finish: \(answer.finishReason), usage: \(answer.usage)")

    print("\n-- streamText --")
    try await runStream(model: model)
}

private func runStream(model: any LanguageModel) async throws {
    let stream = streamText(
        model: model,
        prompt: "List three benefits of Swift concurrency, one per line."
    )
    defer { stream.cancel() }

    var draft = ""
    for try await event in stream {
        switch event {
        case .textDelta(let delta):
            draft += delta
            print(delta, terminator: "")
        case .textSnapshot(let text):
            draft = text
        case .finish(let result):
            print("\nfinish: \(result.finishReason), output tokens: \(result.usage.outputTokens.map(String.init) ?? "unknown")")
        default:
            break
        }
    }
    if !draft.isEmpty && !draft.hasSuffix("\n") {
        print("")
    }
}

/// Runs the full demo: text generation, streaming, a bounded tool loop and structured output.
///
/// The model handle must advertise streaming, tools and structured output. Providers with
/// native tool calling, such as Apple Foundation Models, bridge the registered tools under
/// the hood.
///
/// - Parameters:
///   - model: Model handle to invoke.
///   - providerName: Display label for the example output.
///   - tools: Tools registered with the run.
/// - Throws: `AIError` or `CancellationError` from the SDK.
public func runDemo(model: any LanguageModel, providerName: String, tools: [Tool] = [airportTool]) async throws {
    try await runTextDemo(model: model, providerName: providerName)

    print("\n-- ToolLoopAgent (streamed) --")
    try await runToolDemo(model: model, tools: tools)

    print("\n-- Structured output --")
    try await runStructuredDemo(model: model)
}

private func runToolDemo(model: any LanguageModel, tools: [Tool]) async throws {
    let agent = try ToolLoopAgent(
        model: model,
        tools: tools,
        instructions: "Use the lookup_airport tool when asked about an airport.",
        stopWhen: .stepCount(4)
    )
    let run = agent.stream(prompt: "Which city does SFO serve?")
    defer { run.cancel() }

    for try await event in run {
        switch event {
        case .stepStarted(let number):
            print("step \(number) started")
        case .toolCall(let call):
            print("model requested tool: \(call.name)")
        case .toolResult(let result):
            print("tool \(result.toolName): \(result.isError ? "failed" : "succeeded")")
        case .textDelta(let text):
            print(text, terminator: "")
        case .finish(let result):
            print("\nfinish: \(result.finishReason), steps: \(result.steps.count)")
        default:
            break
        }
    }
}

private func runStructuredDemo(model: any LanguageModel) async throws {
    let result = try await generateText(
        model: model,
        prompt: "Invent a short pancake recipe.",
        output: recipeOutput
    )
    print("title: \(result.output.title)")
    print("ingredients: \(result.output.ingredients.joined(separator: ", "))")
    print("finish: \(result.finishReason)")
}
