import Foundation
import Testing
@testable import SwiftAgentKit

struct Recipe: Codable, Sendable, Equatable {
    let title: String
    let ingredients: [String]
}

struct RecipeMismatch: Decodable, Sendable {
    let title: String
    let ingredients: Int
}

enum WeatherChoice: String, Codable, Sendable {
    case sunny, rainy
}

let recipeSchema: Schema = .object([
    "title": .required(.string()),
    "ingredients": .required(.array(of: .string())),
])

func makeRecipeOutput() -> Output.Object<Recipe> {
    Output.object(
        Recipe.self,
        name: "recipe",
        schema: recipeSchema
    )
}

@Suite("generateText")
struct GenerateTests {
    @Test func generatesPlainTextWithDefaultOverload() async throws {
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                text: "The sky is blue because of Rayleigh scattering.",
                finishReason: .stop,
                usage: TokenUsage(inputTokens: 10, outputTokens: 8, totalTokens: 18)
            ))
        ])
        let answer = try await generateText(
            model: model,
            prompt: "Summarize why the sky is blue in two sentences.",
            instructions: "Be brief."
        )
        #expect(answer.text == "The sky is blue because of Rayleigh scattering.")
        #expect(answer.output == answer.text)
        #expect(answer.finishReason == .stop)
        #expect(answer.usage == TokenUsage(inputTokens: 10, outputTokens: 8, totalTokens: 18))
        #expect(answer.steps.count == 1)
        #expect(answer.steps[0].number == 1)
        #expect(answer.steps[0].text == answer.text)
        #expect(answer.pendingToolCalls.isEmpty)
        #expect(model.callCount == 1)
        let request = try #require(model.recordedRequests.first)
        #expect(request.instructions == "Be brief.")
        #expect(request.messages == [.user("Summarize why the sky is blue in two sentences.")])
        #expect(request.output == .text)
        #expect(request.tools.isEmpty)
        #expect(answer.conversation.messages == [.user("Summarize why the sky is blue in two sentences."), .assistant(answer.text)])
    }

    @Test func sendsMessageHistoryAndConversationContinuation() async throws {
        let identity = ModelIdentity(providerID: "mock", modelID: "m1")
        let continuation = ModelContinuation(providerID: "mock", modelID: "m1", payload: .object(["opaque": .string("secret")]))
        let conversation = Conversation(
            messages: [.user("hi"), .assistant("hello"), .user("again")],
            continuation: continuation
        )
        let model = MockLanguageModel(identity: identity, replies: [.step(ModelStep(text: "ok"))])
        let result = try await generateText(model: model, conversation: conversation)
        #expect(result.conversation.messages.last == .assistant("ok"))
        #expect(result.conversation.continuation == nil)
        let request = try #require(model.recordedRequests.first)
        #expect(request.messages == conversation.messages)
        #expect(request.continuation == continuation)

        let portableModel = MockLanguageModel(identity: identity, replies: [.step(ModelStep(text: "switched"))])
        let switched = try await generateText(model: portableModel, conversation: conversation.portable)
        #expect(switched.text == "switched")
        #expect(try #require(portableModel.recordedRequests.first).continuation == nil)
    }

    @Test func rejectsForeignContinuationEnvelope() async {
        let continuation = ModelContinuation(providerID: "other", modelID: "x", payload: .null)
        let conversation = Conversation(messages: [.user("hi")], continuation: continuation)
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "never"))])
        let error = await expectThrown { try await generateText(model: model, conversation: conversation) }
        expectAIError(error, kind: .configuration)
        #expect(model.callCount == 0)
    }

    @Test func rejectsInvalidInputCombinations() async {
        let model = MockLanguageModel(replies: [])
        let both = await expectThrown { try await generateText(model: model, prompt: "b", messages: [.user("a")]) }
        expectAIError(both, kind: .configuration)
        let none = await expectThrown { try await generateText(model: model) }
        expectAIError(none, kind: .configuration)
        let emptyMessages = await expectThrown { try await generateText(model: model, messages: []) }
        expectAIError(emptyMessages, kind: .configuration)
        let emptyConversation = await expectThrown { try await generateText(model: model, conversation: Conversation()) }
        expectAIError(emptyConversation, kind: .configuration)
        #expect(model.callCount == 0)
    }

    @Test func checksCapabilitiesBeforeCallingModel() async {
        let textOnly = MockLanguageModel(
            identity: ModelIdentity(providerID: "mock", modelID: "text"),
            capabilities: ModelCapabilities(streaming: true, tools: false, structuredOutput: false),
            replies: [.step(ModelStep(text: "no"))]
        )
        let tool = makeLookupTool()
        let toolError = await expectThrown {
            try await generateText(model: textOnly, prompt: "x", tools: [tool])
        }
        expectAIError(toolError, kind: .unsupportedCapability)

        let structuredError = await expectThrown {
            try await generateText(model: textOnly, prompt: "x", output: makeRecipeOutput())
        }
        expectAIError(structuredError, kind: .unsupportedCapability)
        #expect(textOnly.callCount == 0)
    }

    @Test func rejectsCombiningToolsAndStructuredOutput() async {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "{}"))])
        let error = await expectThrown {
            try await generateText(model: model, prompt: "x", tools: [makeLookupTool()], output: makeRecipeOutput())
        }
        expectAIError(error, kind: .unsupportedCapability)
        #expect(model.callCount == 0)
    }

    @Test func generatesValidatedStructuredObject() async throws {
        let json = #"{"title":"Pancakes","ingredients":["flour","milk"]}"#
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: json, finishReason: .stop, usage: TokenUsage(inputTokens: 5)))
        ])
        let recipeOutput = makeRecipeOutput()
        let result = try await generateText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput
        )
        #expect(result.output == Recipe(title: "Pancakes", ingredients: ["flour", "milk"]))
        #expect(result.text == json)
        let request = try #require(model.recordedRequests.first)
        #expect(request.output == .structured(name: "recipe", schema: recipeSchema))
    }

    @Test func distinguishesStructuredFailureOutcomes() async {
        // Refusal
        let refusalModel = MockLanguageModel(replies: [.step(ModelStep(text: "{}", finishReason: .refusal))])
        let refusal = await expectThrown { try await generateText(model: refusalModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(refusal, kind: .refusal)

        // Content filter
        let filterModel = MockLanguageModel(replies: [.step(ModelStep(text: "{}", finishReason: .contentFilter))])
        let filtered = await expectThrown { try await generateText(model: filterModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(filtered, kind: .refusal)

        // Truncation
        let truncatedModel = MockLanguageModel(replies: [.step(ModelStep(text: #"{"title":"Pan"#, finishReason: .length))])
        let truncated = await expectThrown { try await generateText(model: truncatedModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(truncated, kind: .incompleteObject)

        // Invalid JSON
        let invalidJSONModel = MockLanguageModel(replies: [.step(ModelStep(text: #"{"title":"Pan",}"#))])
        let invalidJSON = await expectThrown { try await generateText(model: invalidJSONModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(invalidJSON, kind: .invalidJSON)

        // Duplicate keys
        let duplicateModel = MockLanguageModel(replies: [.step(ModelStep(text: #"{"title":"A","title":"B","ingredients":[]}"#))])
        let duplicate = await expectThrown { try await generateText(model: duplicateModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(duplicate, kind: .invalidJSON)

        // Schema validation failure
        let schemaModel = MockLanguageModel(replies: [.step(ModelStep(text: #"{"title":"A","ingredients":[1,2]}"#))])
        let schemaError = await expectThrown { try await generateText(model: schemaModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(schemaError, kind: .schema)
        if let aiError = schemaError as? AIError {
            #expect(aiError.path == "/ingredients/0")
            #expect(aiError.issues.count == 2)
            #expect(aiError.issues.first?.code == .typeMismatch(expected: "string", actual: "number"))
        }

        // Decodable mismatch after schema passes
        let mismatchSchema: Schema = .object([
            "title": .required(.string()),
            "ingredients": .required(.string()),
        ])
        let mismatchOutput = Output.object(RecipeMismatch.self, name: "recipe", schema: mismatchSchema)
        let mismatchModel = MockLanguageModel(replies: [.step(ModelStep(text: #"{"title":"A","ingredients":"flour"}"#))])
        let mismatch = await expectThrown { try await generateText(model: mismatchModel, prompt: "x", output: mismatchOutput) }
        expectAIError(mismatch, kind: .decoding)
        if let aiError = mismatch as? AIError {
            #expect(aiError.path == "/ingredients")
            #expect(!aiError.description.contains("flour"))
        }

        // Tool-call finish reason for structured request
        let toolFinishModel = MockLanguageModel(replies: [.step(ModelStep(text: "{}", finishReason: .toolCalls))])
        let toolFinish = await expectThrown { try await generateText(model: toolFinishModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(toolFinish, kind: .malformedProtocol)
    }

    @Test func generatesStructuredArrayAndEnumeration() async throws {
        let arrayOutput = Output.array(Recipe.self, name: "recipes", elementSchema: recipeSchema)
        let arrayModel = MockLanguageModel(replies: [
            .step(ModelStep(text: #"[{"title":"A","ingredients":["x"]},{"title":"B","ingredients":[]}]"#))
        ])
        let arrayResult = try await generateText(model: arrayModel, prompt: "two", output: arrayOutput)
        #expect(arrayResult.output.count == 2)
        #expect(arrayResult.output[1].title == "B")
        #expect(try #require(arrayModel.recordedRequests.first).output == .structured(name: "recipes", schema: .array(of: recipeSchema)))

        let enumOutput = Output.enumeration(WeatherChoice.self, name: "weather", cases: ["sunny", "rainy"])
        let enumModel = MockLanguageModel(replies: [.step(ModelStep(text: #""sunny""#))])
        let enumResult = try await generateText(model: enumModel, prompt: "weather", output: enumOutput)
        #expect(enumResult.output == .sunny)

        let badEnum = MockLanguageModel(replies: [.step(ModelStep(text: #""snowy""#))])
        let enumError = await expectThrown { try await generateText(model: badEnum, prompt: "weather", output: enumOutput) }
        expectAIError(enumError, kind: .schema)
    }

    @Test func outputConfigurationErrorsFailBeforeModelCall() async {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "{}"))])
        let badRoot = Output.object(Recipe.self, name: "r", schema: .string())
        let rootError = await expectThrown { try await generateText(model: model, prompt: "x", output: badRoot) }
        expectAIError(rootError, kind: .configuration)

        let invalidSchema = Output.object(Recipe.self, name: "r", schema: .object(["title": .required(.string(minLength: 3, maxLength: 1))]))
        let schemaError = await expectThrown { try await generateText(model: model, prompt: "x", output: invalidSchema) }
        expectAIError(schemaError, kind: .configuration)

        let emptyEnum = Output.enumeration(WeatherChoice.self, name: "w", cases: [])
        let enumError = await expectThrown { try await generateText(model: model, prompt: "x", output: emptyEnum) }
        expectAIError(enumError, kind: .configuration)
        #expect(model.callCount == 0)
    }

    @Test func middlewareTransformsRequestOncePerStep() async throws {
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "ok"))])
        let runtime = AIRuntime(middleware: [.transformRequest { request in
            var request = request
            request.maxOutputTokens = 400
            request.temperature = 0.2
            return request
        }])
        _ = try await generateText(model: model, prompt: "Define SSE.", runtime: runtime)
        let request = try #require(model.recordedRequests.first)
        #expect(request.maxOutputTokens == 400)
        #expect(request.temperature == 0.2)
    }

    @Test func middlewareWrapperCanProduceSyntheticResponseAndCannotCallNextTwice() async throws {
        let syntheticRuntime = AIRuntime(middleware: [.wrapGenerate { request, next in
            _ = request
            _ = next
            return ModelStep(text: "cached", finishReason: .stop, usage: TokenUsage(inputTokens: 1, outputTokens: 1))
        }])
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "live"))])
        let synthetic = try await generateText(model: model, prompt: "x", runtime: syntheticRuntime)
        #expect(synthetic.text == "cached")
        #expect(model.callCount == 0)

        let doubleNext = AIRuntime(middleware: [.wrapGenerate { request, next in
            _ = try await next(request)
            return try await next(request)
        }])
        let doubleModel = MockLanguageModel(replies: [.step(ModelStep(text: "one")), .step(ModelStep(text: "two"))])
        let error = await expectThrown { try await generateText(model: doubleModel, prompt: "x", runtime: doubleNext) }
        expectAIError(error, kind: .configuration)
    }

    @Test func middlewareCannotChangeOutputOrTools() async {
        let runtime = AIRuntime(middleware: [.transformRequest { request in
            var request = request
            request.output = .text
            return request
        }])
        let model = MockLanguageModel(replies: [.step(ModelStep(text: "{\"title\":\"A\",\"ingredients\":[]}"))])
        let error = await expectThrown { try await generateText(model: model, prompt: "x", output: makeRecipeOutput(), runtime: runtime) }
        expectAIError(error, kind: .configuration)
        #expect(model.callCount == 0)
    }

    @Test func telemetryReceivesRedactedRunAndStepEvents() async throws {
        let recorder = TelemetryRecorder()
        let runtime = AIRuntime(telemetry: recorder.sink)
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: "secret answer", usage: TokenUsage(inputTokens: 3, outputTokens: 2, totalTokens: 5)))
        ])
        let result = try await generateText(model: model, prompt: "secret prompt", runtime: runtime)
        let names = recorder.names()
        #expect(names == ["run.start", "step.start", "attempt.start", "attempt.finish", "step.finish", "run.finish"])
        #expect(recorder.events.allSatisfy { $0.runID == result.runID })
        let runFinish = try #require(recorder.events.last)
        #expect(runFinish.status == .success)
        #expect(runFinish.usage == result.usage)
        #expect(runFinish.finishReason == .stop)
        let stepFinish = try #require(recorder.events.first(where: { $0.name == "step.finish" }))
        #expect(stepFinish.step == 1)
        #expect(stepFinish.usage == TokenUsage(inputTokens: 3, outputTokens: 2, totalTokens: 5))
        for event in recorder.events {
            let dumped = String(describing: event)
            #expect(!dumped.contains("secret prompt"))
            #expect(!dumped.contains("secret answer"))
        }
    }

    @Test func propagatesModelErrorsAndWrapsUnknownOnes() async {
        let authError = AIError(kind: .providerAuthentication, message: "Bad key.")
        let model = MockLanguageModel(replies: [.failure(authError)])
        let error = await expectThrown { try await generateText(model: model, prompt: "x") }
        expectAIError(error, kind: .providerAuthentication)
        #expect((error as? AIError)?.message == "Bad key.")
    }

    @Test func schemaGateRejectsValuesDecodableAloneWouldAccept() async {
        let extraModel = MockLanguageModel(replies: [
            .step(ModelStep(text: #"{"title":"A","ingredients":[],"extra":true}"#))
        ])
        let extra = await expectThrown { try await generateText(model: extraModel, prompt: "x", output: makeRecipeOutput()) }
        expectAIError(extra, kind: .schema)
        if let aiError = extra as? AIError {
            #expect(aiError.path == "/extra")
            #expect(aiError.issues.first?.code == .additionalProperty)
            #expect(aiError.providerID == "mock")
            #expect(aiError.modelID == "mock-model")
        }

        let constrainedSchema: Schema = .object([
            "title": .required(.string(allowed: ["Pancakes"])),
            "ingredients": .required(.array(of: .string(), maxItems: 1)),
        ])
        let constrained = Output.object(Recipe.self, name: "recipe", schema: constrainedSchema)
        let maxItemsModel = MockLanguageModel(replies: [
            .step(ModelStep(text: #"{"title":"Pancakes","ingredients":["a","b"]}"#))
        ])
        let maxItems = await expectThrown { try await generateText(model: maxItemsModel, prompt: "x", output: constrained) }
        expectAIError(maxItems, kind: .schema)
        if let aiError = maxItems as? AIError {
            #expect(aiError.path == "/ingredients")
            #expect(aiError.issues.first?.code == .maxItems(1))
        }
    }

    @Test func designStreamAndTextOutputCallSitesCompile() async throws {
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: "story")),
            .step(ModelStep(text: "plain")),
        ])
        let active: TextStream? = streamText(model: model, prompt: "Tell a one-paragraph story.")
        defer { active?.cancel() }
        var draft = ""
        var finalText = ""
        for try await event in try #require(active) {
            switch event {
            case .textDelta(let delta):
                draft += delta
            case .textSnapshot(let text):
                draft = text
            case .finish(let result):
                finalText = result.text
            default:
                break
            }
        }
        #expect(draft == "story")
        #expect(finalText == "story")

        let plain = try await generateText(model: model, prompt: "plain", output: Output.text)
        #expect(plain.output == "plain")
    }

    @Test func designCallSiteSyntaxCompiles() async throws {
        let recipeOutput = Output.object(
            Recipe.self,
            name: "recipe",
            schema: .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string()))
            ])
        )
        let json = #"{"title":"Toast","ingredients":["bread"]}"#
        let model = MockLanguageModel(replies: [.step(ModelStep(text: json))])
        let recipe = try await generateText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput
        ).output
        #expect(recipe.title == "Toast")
    }
}

@Suite("ModelRegistry and messages")
struct ModelRegistryTests {
    @Test func resolvesRegisteredAliasesAndRejectsUnknownOnes() async throws {
        let model = MockLanguageModel(replies: [])
        let embedding = TestEmbeddingModel { values in
            EmbeddingBatch(embeddings: values.map { _ in [1, 2] })
        }
        let registry = ModelRegistry(languageModels: ["writing": model], embeddingModels: ["search": embedding])
        let resolved = try registry.languageModel(named: "writing")
        #expect(resolved.identity == model.identity)
        let resolvedEmbedding = try registry.embeddingModel(named: "search")
        #expect(resolvedEmbedding.identity == embedding.identity)
        #expect(registry.languageModelAliases == ["writing"])
        #expect(registry.embeddingModelAliases == ["search"])

        let unknownLanguage = await expectThrown { try registry.languageModel(named: "missing") }
        expectAIError(unknownLanguage, kind: .configuration)
        let unknownEmbedding = await expectThrown { try registry.embeddingModel(named: "missing") }
        expectAIError(unknownEmbedding, kind: .configuration)
    }

    @Test func messageHelpersAndConversationAreValueTypes() {
        let conversation = Conversation()
            .appending(.user("hi"))
            .appending(.assistant("hello"))
            .appending(.user("again"))
        #expect(conversation.messages.map(\.role) == [.user, .assistant, .user])
        #expect(conversation.messages[0].text == "hi")
        let toolCall = ToolCall(callID: "c1", name: "t", arguments: .object([:]))
        let result = ToolResult(callID: "c1", toolName: "t", outcome: .success(.object(["x": .number(1)])))
        let assistant = ModelMessage.assistant(toolCalls: [toolCall])
        #expect(assistant.parts == [.toolCall(toolCall)])
        let toolMessage = ModelMessage.user(toolResults: [result])
        #expect(toolMessage.parts == [.toolResult(result)])
        let copy = conversation.appending(contentsOf: [assistant, toolMessage])
        #expect(conversation.messages.count == 3)
        #expect(copy.messages.count == 5)
    }

    @Test func tokenUsageSumsOnlyFieldsReportedByEveryStep() {
        let both = TokenUsage.sum([
            TokenUsage(inputTokens: 1, outputTokens: 2, cachedInputTokens: 1),
            TokenUsage(inputTokens: 3, outputTokens: 4, cachedInputTokens: 0),
        ])
        #expect(both.inputTokens == 4)
        #expect(both.outputTokens == 6)
        #expect(both.cachedInputTokens == 1)
        #expect(both.totalTokens == nil)
        #expect(both.reasoningTokens == nil)

        let partial = TokenUsage.sum([
            TokenUsage(inputTokens: 1, totalTokens: 5),
            TokenUsage(inputTokens: 2),
        ])
        #expect(partial.inputTokens == 3)
        #expect(partial.totalTokens == nil)
        #expect(TokenUsage.sum([]) == .none)
    }

    @Test func continuationDescriptionIsRedacted() {
        let continuation = ModelContinuation(providerID: "openai", modelID: "gpt", payload: .string("super-secret"))
        #expect(!continuation.description.contains("super-secret"))
        #expect(!String(reflecting: continuation).contains("super-secret"))
        #expect(continuation.description.contains("openai"))
        let conversation = Conversation(messages: [.user("private prompt")], continuation: continuation)
        #expect(!conversation.description.contains("super-secret"))
        #expect(!conversation.description.contains("private prompt"))
        #expect(!String(reflecting: conversation).contains("super-secret"))
        #expect(conversation.description.contains("messages: 1"))
    }

    @Test func finishReasonPreservesUnknownProviderValue() throws {
        let reason = FinishReason.unknown("provider_pause")
        let data = try JSONEncoder().encode(reason)
        let decoded = try JSONDecoder().decode(FinishReason.self, from: data)
        #expect(decoded == reason)
        #expect(decoded.description.contains("provider_pause"))
    }

    @Test func mockModelFailsLoudlyWhenScriptExhausted() async {
        let model = MockLanguageModel(replies: [])
        let error = await expectThrown { try await generateText(model: model, prompt: "x") }
        expectAIError(error, kind: .configuration)
    }

    private struct DatedRecord: Codable, Sendable, Equatable {
        let title: String
        let due: Date
    }

    @Test func structuredOutputDecodesISO8601Dates() async throws {
        let schema: Schema = .object([
            "title": .required(.string()),
            "due": .required(.string(format: .dateTime)),
        ])
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: #"{"title":"Ship","due":"2026-12-15T09:30:00Z"}"#, finishReason: .stop))
        ])
        let result = try await generateText(
            model: model,
            prompt: "Make a record.",
            output: Output.object(DatedRecord.self, name: "record", schema: schema)
        )
        #expect(result.output == DatedRecord(
            title: "Ship",
            due: Date(timeIntervalSince1970: 1_797_327_000) // 2026-12-15T09:30:00Z
        ))
        let request = try #require(model.recordedRequests.first)
        #expect(request.output.schema == schema)
    }

    @Test func structuredOutputRejectsNumericDates() async throws {
        let schema: Schema = .object([
            "title": .required(.string()),
            "due": .required(.string(format: .dateTime)),
        ])
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: #"{"title":"Ship","due":1700000000}"#, finishReason: .stop))
        ])
        let error = await expectThrown {
            try await generateText(
                model: model,
                prompt: "Make a record.",
                output: Output.object(DatedRecord.self, name: "record", schema: schema)
            )
        }
        expectAIError(error, kind: .schema)
        if let aiError = error as? AIError {
            #expect(aiError.path == "/due")
        }
    }
}
