#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

private struct CountInput: Codable, Sendable {
    let count: Int
}

private struct DetailedOutput: Codable, Sendable {
    let zeta: String
    let alpha: Int
}

private struct SecretError: Error, CustomStringConvertible {
    var description: String { "secret-value-must-not-leak" }
}

private struct FailingOutput: Encodable, Sendable {
    struct EncodingBoom: Error {}
    func encode(to encoder: Encoder) throws {
        throw EncodingBoom()
    }
}

private actor ToolSpy {
    private(set) var inputs: [String] = []
    private(set) var contexts: [ToolContext] = []

    func record(_ input: String, _ context: ToolContext) {
        inputs.append(input)
        contexts.append(context)
    }

    func count() -> Int { inputs.count }
}

@Suite struct AppleToolBridgeTests {
    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    private func makeAdapter(
        tool: SwiftAgentKit.Tool,
        maxCalls: Int = 16
    ) throws -> (AppleToolAdapter, AppleToolInvocationState) {
        let configuration = try AppleFoundationModelsProvider.prepareConfiguration(
            tools: [tool],
            maxToolCalls: maxCalls,
            identity: AppleTestSupport.identity
        )
        let prepared = try #require(configuration.tools.first)
        let state = AppleToolInvocationState(limit: maxCalls, identity: AppleTestSupport.identity)
        return (prepared.makeAdapter(state: state, identity: AppleTestSupport.identity), state)
    }

    @available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
    private func arguments(_ properties: KeyValuePairs<String, Any>) throws -> AppleGeneratedArguments {
        var pairs: [(String, any ConvertibleToGeneratedContent)] = []
        for pair in properties {
            switch pair.value {
            case let value as String:
                pairs.append((pair.key, value))
            case let value as Int:
                pairs.append((pair.key, value))
            case let value as Bool:
                pairs.append((pair.key, value))
            case let value as GeneratedContent:
                pairs.append((pair.key, value))
            default:
                Issue.record("Unsupported test argument type for \(pair.key).")
            }
        }
        let generated = GeneratedContent(properties: pairs, uniquingKeysWith: { first, _ in first })
        return try AppleGeneratedArguments(generated)
    }

    @Test func bridgedCoreToolValidatesDecodesExecutesAndEncodesSortedJSON() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "code": .required(.string(allowed: ["SFO", "JFK"]))
            ])
            let spy = ToolSpy()
            let coreTool = tool(
                "lookup_airport",
                description: "Look up a city.",
                input: AppleTestInput.self,
                schema: schema
            ) { input, context in
                await spy.record(input.code, context)
                return AppleTestOutput(city: input.code == "SFO" ? "San Francisco" : "New York")
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            #expect(adapter.name == "lookup_airport")
            #expect(adapter.description == "Look up a city.")

            let first = try await adapter.call(arguments: arguments(["code": "SFO"]))
            #expect(first == "{\"city\":\"San Francisco\"}")
            let second = try await adapter.call(arguments: arguments(["code": "JFK"]))
            #expect(second == "{\"city\":\"New York\"}")

            let recorded = await spy.contexts
            #expect(recorded.count == 2)
            #expect(recorded[0].step == 1)
            #expect(recorded[0].callID == "apple-1")
            #expect(recorded[1].step == 1)
            #expect(recorded[1].callID == "apple-2")
        }
    }

    @Test func sortedOutputKeysAreDeterministic() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "code": .required(.string()),
                "extra": .optional(.boolean)
            ])
            let coreTool = tool(
                "detail",
                description: "Detail",
                input: AppleTestInput.self,
                schema: schema
            ) { _, _ in
                DetailedOutput(zeta: "z", alpha: 1)
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            let message = try await adapter.call(arguments: arguments(["code": "SFO"]))
            #expect(message == "{\"alpha\":1,\"zeta\":\"z\"}")
        }
    }

    @Test func schemaViolationNeverInvokesClosureEvenWhenInputDecodes() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "code": .required(.string(allowed: ["SFO", "JFK"]))
            ])
            let spy = ToolSpy()
            let coreTool = tool(
                "lookup_airport",
                description: "Look up a city.",
                input: AppleTestInput.self,
                schema: schema
            ) { input, context in
                await spy.record(input.code, context)
                return AppleTestOutput(city: "Unknown")
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            let message = try await adapter.call(arguments: arguments(["code": "LAX"]))
            #expect(message == "Invalid input for tool 'lookup_airport' at /code: Value is not one of the allowed values.")
            #expect(await spy.count() == 0)

            let missing = try await adapter.call(arguments: AppleGeneratedArguments(GeneratedContent(properties: [:])))
            #expect(missing.contains("Invalid input for tool 'lookup_airport'"))
            #expect(missing.contains("Required property is missing."))
            #expect(await spy.count() == 0)
        }
    }

    @Test func decodingFailureNeverInvokesClosure() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let spy = ToolSpy()
            let schema: Schema = .object([
                "count": .required(.string())
            ])
            let coreTool = tool(
                "count_things",
                description: "Count.",
                input: CountInput.self,
                schema: schema
            ) { input, context in
                await spy.record(String(input.count), context)
                return input.count
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            let message = try await adapter.call(arguments: arguments(["count": "three"]))
            #expect(message == "Tool input for 'count_things' did not match the expected format.")
            #expect(await spy.count() == 0)
        }
    }

    @Test func closureFailureReturnsRedactedModelFacingMessage() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["code": .required(.string())])
            let coreTool = tool(
                "fragile",
                description: "Fails",
                input: AppleTestInput.self,
                schema: schema
            ) { _, _ -> AppleTestOutput in
                throw SecretError()
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            let message = try await adapter.call(arguments: arguments(["code": "SFO"]))
            #expect(message == "Tool 'fragile' failed during execution.")
            #expect(!message.contains("secret"))
        }
    }

    @Test func typedEncodingFailureAndOversizedResultBecomeModelFacingFailures() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["code": .required(.string())])
            let failing = tool(
                "bad_output",
                description: "Bad output",
                input: AppleTestInput.self,
                schema: schema
            ) { _, _ in
                FailingOutput()
            }
            let (badAdapter, _) = try makeAdapter(tool: failing)
            let encodeMessage = try await badAdapter.call(arguments: arguments(["code": "SFO"]))
            #expect(encodeMessage == "Tool 'bad_output' returned a result that could not be encoded.")

            let large = tool(
                "large_output",
                description: "Large output",
                input: AppleTestInput.self,
                schema: schema
            ) { _, _ in
                String(repeating: "a", count: JSONParsingLimits.default.maxBytes + 1)
            }
            let (largeAdapter, _) = try makeAdapter(tool: large)
            let largeMessage = try await largeAdapter.call(arguments: arguments(["code": "SFO"]))
            #expect(largeMessage == "Tool 'large_output' returned a result that exceeds the size limit.")
        }
    }

    @Test func hardToolCallBudgetThrowsTypedConfigurationError() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["code": .required(.string())])
            let spy = ToolSpy()
            let coreTool = tool(
                "lookup",
                description: "Lookup",
                input: AppleTestInput.self,
                schema: schema
            ) { input, context in
                await spy.record(input.code, context)
                return AppleTestOutput(city: "City")
            }
            let (adapter, _) = try makeAdapter(tool: coreTool, maxCalls: 2)
            _ = try await adapter.call(arguments: arguments(["code": "SFO"]))
            _ = try await adapter.call(arguments: arguments(["code": "JFK"]))
            let error = try await AppleTestSupport.requireAIError {
                try await adapter.call(arguments: arguments(["code": "SFO"]))
            }
            #expect(error.kind == .configuration)
            #expect(error.message.contains("budget of 2"))
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")
            #expect(await spy.count() == 2)
        }
    }

    @Test func cancellationPropagatesWithoutInvokingClosure() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["code": .required(.string())])
            let spy = ToolSpy()
            let coreTool = tool(
                "lookup",
                description: "Lookup",
                input: AppleTestInput.self,
                schema: schema
            ) { input, context in
                await spy.record(input.code, context)
                return AppleTestOutput(city: "City")
            }
            let (adapter, _) = try makeAdapter(tool: coreTool)
            let args = try arguments(["code": "SFO"])
            let task = Task { () -> (any Error)? in
                withUnsafeCurrentTask { $0?.cancel() }
                return await AppleTestSupport.captureError {
                    try await adapter.call(arguments: args)
                }
            }
            let error = await task.value
            #expect(error is CancellationError)
            #expect(await spy.count() == 0)
        }
    }
}
#endif
