#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

@Suite struct AppleAvailabilityTests {
    @Test func availableReturnsNoError() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            #expect(AppleModelAvailability.error(for: .available, identity: AppleTestSupport.identity) == nil)
        }
    }

    @Test func unavailableReasonsProduceActionableTypedErrors() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let notEligible = try #require(AppleModelAvailability.error(
                for: SystemLanguageModel.Availability.unavailable(.deviceNotEligible),
                identity: AppleTestSupport.identity
            ))
            #expect(notEligible.kind == .unsupportedCapability)
            #expect(notEligible.message.contains("not eligible"))
            #expect(notEligible.providerID == "apple")
            #expect(notEligible.modelID == "foundation-models")

            let notEnabled = try #require(AppleModelAvailability.error(
                for: SystemLanguageModel.Availability.unavailable(.appleIntelligenceNotEnabled),
                identity: AppleTestSupport.identity
            ))
            #expect(notEnabled.kind == .configuration)
            #expect(notEnabled.message.contains("Apple Intelligence is turned off"))

            let notReady = try #require(AppleModelAvailability.error(
                for: SystemLanguageModel.Availability.unavailable(.modelNotReady),
                identity: AppleTestSupport.identity
            ))
            #expect(notReady.kind == .configuration)
            #expect(notReady.message.contains("not ready"))
            #expect(notReady.message.contains("downloading"))
        }
    }

    @Test func onDeviceMatchesCurrentSystemAvailability() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let provider = AppleFoundationModelsProvider()
            let availability = SystemLanguageModel.default.availability
            if let expected = AppleModelAvailability.error(for: availability, identity: AppleTestSupport.identity) {
                let error = try await AppleTestSupport.requireAIError {
                    try provider.onDevice()
                }
                #expect(error == expected)
            } else {
                let model = try provider.onDevice()
                #expect(model.identity.providerID == "apple")
                #expect(model.identity.modelID == "foundation-models")
                #expect(model.capabilities.streaming)
                #expect(model.capabilities.tools)
                #expect(model.capabilities.structuredOutput)
            }
        }
    }

    @Test func providerRejectsInvalidNativeToolConfiguration() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let identity = AppleTestSupport.identity
            let toolSchema: Schema = .object(["code": .required(.string())])
            let valid = tool("lookup", description: "Lookup", input: AppleTestInput.self, schema: toolSchema) { input, _ in
                AppleTestOutput(city: input.code)
            }

            let zeroBudget = try await AppleTestSupport.requireAIError {
                try AppleFoundationModelsProvider.prepareConfiguration(tools: [], maxToolCalls: 0, identity: identity)
            }
            #expect(zeroBudget.kind == .configuration)
            #expect(zeroBudget.path == "maxToolCalls")

            let emptyName = tool("", description: "Empty", input: AppleTestInput.self, schema: toolSchema) { input, _ in
                AppleTestOutput(city: input.code)
            }
            let emptyNameError = try await AppleTestSupport.requireAIError {
                try AppleFoundationModelsProvider.prepareConfiguration(tools: [emptyName], maxToolCalls: 4, identity: identity)
            }
            #expect(emptyNameError.kind == .configuration)
            #expect(emptyNameError.message.contains("must not be empty"))

            let duplicateError = try await AppleTestSupport.requireAIError {
                try AppleFoundationModelsProvider.prepareConfiguration(tools: [valid, valid], maxToolCalls: 4, identity: identity)
            }
            #expect(duplicateError.kind == .configuration)
            #expect(duplicateError.message.contains("Duplicate"))
            #expect(duplicateError.message.contains("lookup"))

            let invalidTool = tool("bad", description: "Bad", input: AppleTestInput.self, schema: .object(["bio": .required(.string(minLength: 1))])) { input, _ in
                AppleTestOutput(city: input.code)
            }
            let schemaError = try await AppleTestSupport.requireAIError {
                try AppleFoundationModelsProvider.prepareConfiguration(tools: [invalidTool], maxToolCalls: 4, identity: identity)
            }
            #expect(schemaError.kind == .unsupportedCapability)
            #expect(schemaError.path == "/bio")
            #expect(schemaError.message.contains("Tool 'bad'"))
            #expect(schemaError.message.contains("minLength"))

            let nonObject = tool("non_object", description: "Array schema", input: AppleTestInput.self, schema: .array(of: .string())) { input, _ in
                AppleTestOutput(city: input.code)
            }
            let nonObjectError = try await AppleTestSupport.requireAIError {
                try AppleFoundationModelsProvider.prepareConfiguration(tools: [nonObject], maxToolCalls: 4, identity: identity)
            }
            #expect(nonObjectError.kind == .configuration)
            #expect(nonObjectError.message.contains("closed object"))

            let prepared = try AppleFoundationModelsProvider.prepareConfiguration(tools: [valid], maxToolCalls: 3, identity: identity)
            #expect(prepared.tools.count == 1)
            #expect(prepared.maxToolCalls == 3)
        }
    }
}

@Suite struct AppleErrorMappingTests {
    @Test func preservesCancellation() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let mapped = FoundationModelErrorMapper.map(CancellationError(), identity: AppleTestSupport.identity)
            #expect(mapped is CancellationError)
        }
    }

    @Test func fillsContextOnAIErrorWithoutOverwritingExistingContext() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let bare = AIError(kind: .configuration, message: "Bad request.")
            let mapped = try #require(FoundationModelErrorMapper.map(bare, identity: AppleTestSupport.identity) as? AIError)
            #expect(mapped.providerID == "apple")
            #expect(mapped.modelID == "foundation-models")
            #expect(mapped.kind == .configuration)
            #expect(mapped.message == "Bad request.")

            let existing = AIError(kind: .schema, message: "Mismatch.", providerID: "other", modelID: "other-model")
            let preserved = try #require(FoundationModelErrorMapper.map(existing, identity: AppleTestSupport.identity) as? AIError)
            #expect(preserved.providerID == "other")
            #expect(preserved.modelID == "other-model")
        }
    }

    @Test func unwrapsToolCallErrorToUnderlyingTypedError() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["x": .required(.string())])
            let coreTool = tool("probe", description: "Probe", input: AppleTestInput.self, schema: schema) { input, _ in
                AppleTestOutput(city: input.code)
            }
            let configuration = try AppleFoundationModelsProvider.prepareConfiguration(
                tools: [coreTool],
                maxToolCalls: 4,
                identity: AppleTestSupport.identity
            )
            let prepared = try #require(configuration.tools.first)
            let state = AppleToolInvocationState(limit: 4, identity: AppleTestSupport.identity)
            let adapter = prepared.makeAdapter(state: state, identity: AppleTestSupport.identity)

            let budgetError = AIError(kind: .configuration, message: "Budget exceeded.")
            let wrapped = LanguageModelSession.ToolCallError(tool: adapter, underlyingError: budgetError)
            let mapped = try #require(FoundationModelErrorMapper.map(wrapped, identity: AppleTestSupport.identity) as? AIError)
            #expect(mapped.kind == .configuration)
            #expect(mapped.message == "Budget exceeded.")
            #expect(mapped.providerID == "apple")

            let cancelled = LanguageModelSession.ToolCallError(tool: adapter, underlyingError: CancellationError())
            let mappedCancellation = FoundationModelErrorMapper.map(cancelled, identity: AppleTestSupport.identity)
            #expect(mappedCancellation is CancellationError)
        }
    }

    @Test func mapsLegacyGenerationErrorCaseLabels() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let identity = AppleTestSupport.identity
            func kind(_ label: String?) -> AIError {
                FoundationModelErrorMapper.mapLegacyCase(label, identity: identity)
            }
            #expect(kind("exceededContextWindowSize").kind == .providerRejected)
            #expect(kind("exceededContextWindowSize").message.contains("context window"))
            #expect(kind("assetsUnavailable").kind == .configuration)
            #expect(kind("guardrailViolation").kind == .refusal)
            #expect(kind("guardrailViolation").message.contains("guardrails"))
            #expect(kind("unsupportedGuide").kind == .unsupportedCapability)
            #expect(kind("unsupportedLanguageOrLocale").kind == .unsupportedCapability)
            #expect(kind("decodingFailure").kind == .malformedProtocol)
            #expect(kind("rateLimited").kind == .providerQuota)
            #expect(kind("concurrentRequests").kind == .configuration)
            #expect(kind("refusal").kind == .refusal)
            #expect(kind("refusal").message.contains("refused"))
            #expect(kind("somethingNew").kind == .providerRejected)
            #expect(kind(nil).kind == .providerRejected)
            let mapped = kind("refusal")
            #expect(mapped.providerID == "apple")
            #expect(mapped.modelID == "foundation-models")
        }
    }

    #if compiler(>=6.4)
    @Test func mapsLanguageModelErrorCasesOn27OrNewer() throws {
        if #available(macOS 27.0, iOS 27.0, visionOS 27.0, *) {
            let identity = AppleTestSupport.identity
            let context = LanguageModelError.ContextSizeExceeded(
                contextSize: 4096,
                tokenCount: 9000,
                debugDescription: "secret prompt text"
            )
            let contextError = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.contextSizeExceeded(context),
                identity: identity
            ) as? AIError)
            #expect(contextError.kind == .providerRejected)
            #expect(contextError.message.contains("context window"))
            #expect(!contextError.message.contains("secret"))

            let rateLimited = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.rateLimited(.init(resetDate: nil, debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            #expect(rateLimited.kind == .providerQuota)
            #expect(!rateLimited.message.contains("secret"))

            let guardrail = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.guardrailViolation(.init(debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            #expect(guardrail.kind == .refusal)
            #expect(guardrail.message.contains("guardrails"))

            let refusal = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.refusal(.init(explanation: "secret", debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            #expect(refusal.kind == .refusal)
            #expect(refusal.message.contains("refused"))
            #expect(!refusal.message.contains("secret"))

            let transcript = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.unsupportedTranscriptContent(.init(unsupportedContent: [], debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            #expect(transcript.kind == .unsupportedCapability)

            let guide = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.unsupportedGenerationGuide(.init(schemaName: "schema", debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            #expect(guide.kind == .unsupportedCapability)

            let timeout = try #require(FoundationModelErrorMapper.map(
                LanguageModelError.timeout(.init(debugDescription: "secret")),
                identity: identity
            ) as? AIError)
            if case .timeout(let phase) = timeout.kind {
                #expect(phase == .model)
            } else {
                Issue.record("Expected a timeout error kind.")
            }
            #expect(!timeout.message.contains("secret"))

            let sessionError = try #require(FoundationModelErrorMapper.map(
                LanguageModelSession.Error.concurrentRequests,
                identity: identity
            ) as? AIError)
            #expect(sessionError.kind == .configuration)
        }
    }
    #endif

    @Test func directCallsWithToolDescriptorsAreRejectedWhenRunnerIsBypassed() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let model = AppleFoundationModel(identity: AppleTestSupport.identity, maxToolCalls: 4)
            #expect(model.capabilities.tools)
            let descriptor = ToolDescriptor(
                name: "lookup",
                description: "Lookup",
                schema: .object(["code": .required(.string())])
            )
            let request = ModelRequest(messages: [.user("Hi")], tools: [descriptor])
            let error = try await AppleTestSupport.requireAIError {
                try await model.generate(request)
            }
            #expect(error.kind == .unsupportedCapability)
            #expect(error.path == "tools")
            #expect(error.message.contains("generateText"))

            var iterator = model.stream(request).makeAsyncIterator()
            var streamError: (any Error)?
            do {
                _ = try await iterator.next()
            } catch {
                streamError = error
            }
            let aiStreamError = try #require(streamError as? AIError)
            #expect(aiStreamError.kind == .unsupportedCapability)
            #expect(aiStreamError.path == "tools")
        }
    }
    @Test func nativeToolsRejectExplicitStopWhenBeforeSessionStarts() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object(["code": .required(.string())])
            let lookup = tool(
                "lookup",
                description: "Lookup",
                input: AppleTestInput.self,
                schema: schema
            ) { input, _ in
                AppleTestOutput(city: input.code)
            }
            let model = AppleFoundationModel(identity: AppleTestSupport.identity, maxToolCalls: 4)
            let error = try await AppleTestSupport.requireAIError {
                try await generateText(
                    model: model,
                    prompt: "Which city?",
                    tools: [lookup],
                    stopWhen: .stepCount(2)
                )
            }
            #expect(error.kind == .unsupportedCapability)
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")
        }
    }

    @Test func errorMapperPreservesRetryabilityOverride() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let original = AIError(kind: .transport, message: "Do not retry.", retryable: false)
            let mapped = try #require(FoundationModelErrorMapper.map(original, identity: AppleTestSupport.identity) as? AIError)
            #expect(mapped.providerID == "apple")
            #expect(mapped.modelID == "foundation-models")
            #expect(mapped.isRetryable == false)
        }
    }

    @Test func providerAndModelDescriptionsReflectionAndDumpAreSafe() {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let provider = AppleFoundationModelsProvider()
            let model = AppleFoundationModel(identity: AppleTestSupport.identity, maxToolCalls: 4)
            var dumpedProvider = ""
            dump(provider, to: &dumpedProvider)
            var dumpedModel = ""
            dump(model, to: &dumpedModel)
            #expect(String(describing: provider).contains("AppleFoundationModelsProvider"))
            #expect(String(describing: model).contains("AppleFoundationModel"))
            #expect(String(reflecting: model).contains("AppleFoundationModel"))
            #expect(!dumpedProvider.contains("secret"))
            #expect(!dumpedModel.contains("secret"))
            #expect(Mirror(reflecting: provider).children.isEmpty)
            #expect(Mirror(reflecting: model).children.isEmpty)
        }
    }

}
#endif
