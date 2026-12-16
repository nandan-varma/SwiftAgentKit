#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

@Suite struct AppleRequestPlannerTests {
    @Test func buildsInstructionsTranscriptAndPromptFromPortableMessages() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let request = ModelRequest(
                messages: [
                    .user("My name is Ada."),
                    .assistant("Hello Ada."),
                    .user("What is my name?")
                ],
                instructions: "Be brief.",
                temperature: 0.25,
                maxOutputTokens: 120
            )
            let plan = try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            #expect(plan.promptText == "What is my name?")
            #expect(plan.structuredSchema == nil)
            #expect(plan.options.temperature == 0.25)
            #expect(plan.options.maximumResponseTokens == 120)
            #expect(plan.transcript.count == 3)
            #expect(AppleTestSupport.entryTexts(plan.transcript[0]) == ["Be brief."])
            #expect(AppleTestSupport.entryTexts(plan.transcript[1]) == ["My name is Ada."])
            #expect(AppleTestSupport.entryTexts(plan.transcript[2]) == ["Hello Ada."])
            if case .instructions = plan.transcript[0] {
            } else {
                Issue.record("Expected an instructions transcript entry.")
            }
            if case .prompt = plan.transcript[1] {
            } else {
                Issue.record("Expected a prompt transcript entry.")
            }
            if case .response = plan.transcript[2] {
            } else {
                Issue.record("Expected a response transcript entry.")
            }
        }
    }

    @Test func singlePromptProducesEmptyHistoryAndNoInstructionEntryWhenInstructionsEmpty() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let request = ModelRequest(
                messages: [.user(parts: [.text("First "), .text("second")])],
                instructions: ""
            )
            let plan = try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            #expect(plan.transcript.isEmpty)
            #expect(plan.promptText == "First second")
            #expect(plan.options.temperature == nil)
            #expect(plan.options.maximumResponseTokens == nil)
        }
    }

    @Test func lowersStructuredOutputSchemaWithRequestedName() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string()))
            ])
            let request = ModelRequest(
                messages: [.user("Make a recipe.")],
                output: .structured(name: "recipe", schema: schema)
            )
            let plan = try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            let lowered = try #require(plan.structuredSchema)
            let json = try AppleTestSupport.schemaJSON(lowered)
            #expect(json["title"] as? String == "Recipe")
        }
    }

    @Test func rejectsEmptyMessages() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let error = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(ModelRequest(messages: []), identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .configuration)
            #expect(error.path == "messages")
        }
    }

    @Test func rejectsFinalMessageThatIsNotAUserPrompt() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let request = ModelRequest(messages: [
                .user("Hi"),
                .assistant("Hello")
            ])
            let error = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .configuration)
            #expect(error.path == "/messages/1/role")
        }
    }

    @Test func rejectsMessageWithNoParts() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let request = ModelRequest(messages: [
                ModelMessage(role: .user, parts: [])
            ])
            let error = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .configuration)
            #expect(error.path == "/messages/0")
        }
    }

    @Test func rejectsPortableToolCallAndToolResultHistoryWithPointers() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let call = ToolCall(callID: "call-1", name: "lookup", arguments: .object(["code": .string("SFO")]))
            let callRequest = ModelRequest(messages: [
                .user("Look it up."),
                .assistant(parts: [.toolCall(call)]),
                .user("Done?")
            ])
            let callError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(callRequest, identity: AppleTestSupport.identity)
            }
            #expect(callError.kind == .unsupportedCapability)
            #expect(callError.path == "/messages/1/parts/0")
            #expect(callError.message.contains("tool-call"))

            let result = ToolResult(callID: "call-1", toolName: "lookup", outcome: .success(.object(["city": .string("San Francisco")])))
            let resultRequest = ModelRequest(messages: [
                .user(parts: [.text("Here is the result"), .toolResult(result)]),
                .assistant("Thanks"),
                .user("Continue")
            ])
            let resultError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(resultRequest, identity: AppleTestSupport.identity)
            }
            #expect(resultError.kind == .unsupportedCapability)
            #expect(resultError.path == "/messages/0/parts/1")
            #expect(resultError.message.contains("tool-result"))
        }
    }

    @Test func acceptsToolDescriptorsAndRejectsContinuationEnvelopes() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let descriptor = ToolDescriptor(
                name: "lookup",
                description: "Lookup",
                schema: .object(["code": .required(.string())])
            )
            let toolsRequest = ModelRequest(
                messages: [.user("Hi")],
                tools: [descriptor]
            )
            let plan = try AppleRequestPlanner.makePlan(toolsRequest, identity: AppleTestSupport.identity)
            #expect(plan.promptText == "Hi")
            #expect(plan.structuredSchema == nil)

            let structuredToolsRequest = ModelRequest(
                messages: [.user("Hi")],
                output: .structured(name: "value", schema: .object([:])),
                tools: [descriptor]
            )
            let structuredError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(structuredToolsRequest, identity: AppleTestSupport.identity)
            }
            #expect(structuredError.kind == .unsupportedCapability)
            #expect(structuredError.path == "tools")

            let continuation = ModelContinuation(
                providerID: "apple",
                modelID: "foundation-models",
                payload: .object([:])
            )
            let requestsWithContinuation = ModelRequest(
                messages: [.user("Hi")],
                continuation: continuation
            )
            let continuationError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(requestsWithContinuation, identity: AppleTestSupport.identity)
            }
            #expect(continuationError.kind == .unsupportedCapability)
            #expect(continuationError.path == "continuation")
        }
    }

    @Test func rejectsUnsupportedSamplingOptionsBeforeModelCall() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let topPRequest = ModelRequest(messages: [.user("Hi")], topP: 0.9)
            let topPError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(topPRequest, identity: AppleTestSupport.identity)
            }
            #expect(topPError.kind == .unsupportedCapability)
            #expect(topPError.path == "topP")
            #expect(topPError.message.contains("topP"))

            let stopRequest = ModelRequest(messages: [.user("Hi")], stopSequences: ["STOP"])
            let stopError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(stopRequest, identity: AppleTestSupport.identity)
            }
            #expect(stopError.kind == .unsupportedCapability)
            #expect(stopError.path == "stopSequences")
            #expect(stopError.message.contains("stopSequences"))

            let temperatureRequest = ModelRequest(messages: [.user("Hi")], temperature: .nan)
            let temperatureError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(temperatureRequest, identity: AppleTestSupport.identity)
            }
            #expect(temperatureError.kind == .configuration)
            #expect(temperatureError.path == "temperature")

            let maxTokensRequest = ModelRequest(messages: [.user("Hi")], maxOutputTokens: 0)
            let maxTokensError = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(maxTokensRequest, identity: AppleTestSupport.identity)
            }
            #expect(maxTokensError.kind == .configuration)
            #expect(maxTokensError.path == "maxOutputTokens")
        }
    }

    @Test func propagatesUnsupportedStructuredSchemaConstraint() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "bio": .required(.string(minLength: 2))
            ])
            let request = ModelRequest(
                messages: [.user("Write a bio.")],
                output: .structured(name: "profile", schema: schema)
            )
            let error = try await AppleTestSupport.requireAIError {
                try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .unsupportedCapability)
            #expect(error.path == "/bio")
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")
        }
    }

    @Test func validatesFinalGuidedOutputAgainstPortableSchema() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string()),
                "count": .required(.integer(minimum: 1))
            ])
            try AppleRequestPlan.validate(
                .object(["title": .string("Pancakes"), "count": .number(2)]),
                portableSchema: schema,
                identity: AppleTestSupport.identity
            )
            let error = try await AppleTestSupport.requireAIError {
                try AppleRequestPlan.validate(
                    .object(["title": .string("Pancakes"), "count": .number(0)]),
                    portableSchema: schema,
                    identity: AppleTestSupport.identity
                )
            }
            #expect(error.kind == .schema)
            #expect(error.path == "/count")
            #expect(error.issues.count == 1)
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")
        }
    }

    @Test func missingInstructionsOmitInstructionsEntry() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let request = ModelRequest(messages: [.user("A"), .assistant("B"), .user("C")])
            let plan = try AppleRequestPlanner.makePlan(request, identity: AppleTestSupport.identity)
            #expect(plan.transcript.count == 2)
            if case .prompt = plan.transcript[0] {
            } else {
                Issue.record("Expected history to begin with the first prompt.")
            }
            if case .response = plan.transcript[1] {
            } else {
                Issue.record("Expected history to contain the assistant response.")
            }
        }
    }
}
#endif
