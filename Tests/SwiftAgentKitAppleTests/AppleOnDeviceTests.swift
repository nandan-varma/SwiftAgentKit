#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

// Opt-in on-device suite: SWIFT_AGENT_KIT_APPLE_LIVE=1 (or SWIFT_AGENT_KIT_LIVE=1) swift test --filter AppleOnDeviceTests
private let appleLiveTestsEnabled =
    ProcessInfo.processInfo.environment["SWIFT_AGENT_KIT_APPLE_LIVE"] == "1"
    || ProcessInfo.processInfo.environment["SWIFT_AGENT_KIT_LIVE"] == "1"

private struct LiveRecipe: Codable, Sendable, Hashable {
    let title: String
    let ingredients: [String]
}

private struct LiveAirportInput: Codable, Sendable {
    let code: String
}

private struct LiveAirport: Codable, Sendable {
    let city: String
}

private actor LiveToolRecorder {
    private(set) var calls: [(code: String, context: ToolContext)] = []

    func record(_ code: String, context: ToolContext) {
        calls.append((code, context))
    }

    func count() -> Int { calls.count }
}

@Suite(.enabled(if: appleLiveTestsEnabled))
struct AppleOnDeviceTests {
    @Test func generatesTextAndReportsStopWithEmptyUsage() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let model = try AppleFoundationModelsProvider().onDevice()
            let result = try await generateText(
                model: model,
                prompt: "Reply with the single word: ready."
            )
            #expect(!result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(result.finishReason == .stop)
            #expect(result.usage.isEmpty)
            #expect(result.steps.count == 1)
            #expect(result.conversation.messages.count == 2)
            #expect(result.conversation.continuation == nil)
        }
    }

    @Test func streamsTextIncrementallyAndEndsWithOneAuthoritativeFinish() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let model = try AppleFoundationModelsProvider().onDevice()
            let stream = streamText(
                model: model,
                prompt: "Count from one to five separated by spaces."
            )
            defer { stream.cancel() }
            var rebuilt = ""
            var finishCount = 0
            var finishedText = ""
            var sawDelta = false
            var eventAfterFinish = false
            for try await event in stream {
                if finishCount > 0 {
                    eventAfterFinish = true
                }
                switch event {
                case .textDelta(let delta):
                    sawDelta = true
                    rebuilt += delta
                case .textSnapshot(let text):
                    rebuilt = text
                case .finish(let result):
                    finishCount += 1
                    finishedText = result.text
                default:
                    break
                }
            }
            #expect(finishCount == 1)
            #expect(!eventAfterFinish)
            #expect(sawDelta)
            #expect(!finishedText.isEmpty)
            #expect(rebuilt == finishedText)
        }
    }

    @Test func replaysPortableTextHistoryThroughTranscript() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let model = try AppleFoundationModelsProvider().onDevice()
            let result = try await generateText(
                model: model,
                messages: [
                    .user("My name is Ada."),
                    .assistant("Hello Ada."),
                    .user("What is my name? Reply with just the name.")
                ],
                instructions: "Be brief."
            )
            #expect(result.text.localizedCaseInsensitiveContains("Ada"))
        }
    }

    @Test func generatesValidatedStructuredObject() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string(), minItems: 2))
            ])
            let model = try AppleFoundationModelsProvider().onDevice()
            let output = Output.object(LiveRecipe.self, name: "recipe", schema: schema)
            let result = try await generateText(
                model: model,
                prompt: "Make a short pancake recipe with at least two ingredients.",
                output: output
            )
            #expect(!result.output.title.isEmpty)
            #expect(result.output.ingredients.count >= 2)
            let json = try JSONValue(parsing: result.text)
            #expect(try schema.validate(json).isEmpty)
            #expect(result.finishReason == .stop)
        }
    }

    @Test func streamsStructuredObjectWithReplaceablePartialsAndValidatedFinish() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string(), minItems: 2))
            ])
            let model = try AppleFoundationModelsProvider().onDevice()
            let output = Output.object(LiveRecipe.self, name: "recipe", schema: schema)
            let stream = streamText(
                model: model,
                prompt: "Make a short pancake recipe with at least two ingredients.",
                output: output
            )
            defer { stream.cancel() }
            var partials: [JSONValue] = []
            var finalRecipe: LiveRecipe?
            var finishCount = 0
            for try await event in stream {
                switch event {
                case .partial(let snapshot):
                    partials.append(snapshot)
                case .finish(let result):
                    finishCount += 1
                    finalRecipe = result.output
                default:
                    break
                }
            }
            #expect(finishCount == 1)
            let recipe = try #require(finalRecipe)
            #expect(!recipe.title.isEmpty)
            #expect(recipe.ingredients.count >= 2)
            for partial in partials {
                let object = try #require(partial.objectValue)
                #expect(Set(object.keys).isSubset(of: ["title", "ingredients"]))
                if let title = object["title"] {
                    if case .string = title {
                    } else {
                        Issue.record("Partial title must be a JSON string.")
                    }
                }
            }
        }
    }

    @Test func callsBridgedNativeToolInsideAppleSession() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "code": .required(.string(allowed: ["SFO", "JFK"]))
            ])
            let recorder = LiveToolRecorder()
            let airportTool = tool(
                "lookup_airport",
                description: "Look up the city served by an airport code.",
                input: LiveAirportInput.self,
                schema: schema
            ) { input, context in
                await recorder.record(input.code, context: context)
                return LiveAirport(city: input.code == "SFO" ? "San Francisco" : "New York")
            }
            let model = try AppleFoundationModelsProvider().onDevice()
            let result = try await generateText(
                model: model,
                prompt: "Use the lookup_airport tool for SFO, then tell me the city it serves.",
                tools: [airportTool]
            )
            #expect(await recorder.count() >= 1)
            #expect(result.text.localizedCaseInsensitiveContains("San Francisco"))
            let calls = await recorder.calls
            #expect(calls.allSatisfy { !$0.context.callID.isEmpty && $0.context.step == 1 })
            #expect(Set(calls.map(\.context.callID)).count == calls.count)
        }
    }
}
#endif
