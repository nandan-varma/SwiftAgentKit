import Foundation
import Testing
import SwiftAgentKit
import SwiftAgentKitOpenAI
import SwiftAgentKitAnthropic
import SwiftAgentKitMacros
#if canImport(SwiftAgentKitApple)
import SwiftAgentKitApple
#endif
#if canImport(SwiftAgentKitUI)
import SwiftAgentKitUI
#endif
#if canImport(SwiftUI)
import SwiftUI
#endif

// Snippets mirrored from README.md. This target exists so every README Swift block is
// type-checked by `swift build --build-tests` and `swift test` on every supported platform.

/// A book in the catalog.
@Schema
struct ReadmeBook: Codable, Sendable {
    /// The display title.
    let title: String
    /// Chapter titles in reading order.
    let chapters: [String]
    /// Optional publication date.
    let published: Date?
}

struct ReadmeRecipe: Codable, Sendable {
    let title: String
    let ingredients: [String]
}

struct ReadmeAirportInput: Codable, Sendable { let code: String }
struct ReadmeAirport: Codable, Sendable { let city: String }

enum ReadmeSnippets {
    static func quickStart(serverAPIKey: String) async throws {
        let openAI = OpenAIProvider(apiKey: serverAPIKey)
        let model = openAI.responses("gpt-4.1")

        let answer = try await generateText(
            model: model,
            prompt: "Summarize why the sky is blue in two sentences."
        )
        print(answer.text)
        print(answer.finishReason, answer.usage)
    }

    static func instructionsAndConversation(model: any LanguageModel) async throws {
        let first = try await generateText(
            model: model,
            prompt: "Remember that the project is called Aurora.",
            instructions: "Answer in one short sentence."
        )

        let second = try await generateText(
            model: model,
            conversation: first.conversation.appending(.user("What is the project called?"))
        )
        print(second.text)
    }

    static func streamingText(model: any LanguageModel) async throws {
        let stream = streamText(model: model, prompt: "Tell a one-paragraph story.")
        defer { stream.cancel() }

        var draft = ""
        for try await event in stream {
            switch event {
            case .textDelta(let delta):
                draft += delta
            case .textSnapshot(let text):
                draft = text
            case .finish(let result):
                print(result.finishReason, result.usage.outputTokens as Any)
            default:
                break
            }
        }
        _ = draft
    }

    static func structuredOutput(model: any LanguageModel) async throws {
        let recipeOutput = Output.object(
            ReadmeRecipe.self,
            name: "recipe",
            schema: .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string())),
            ])
        )

        let recipe = try await generateText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput
        ).output
        print(recipe.title, recipe.ingredients)
    }

    static func structuredStreaming(model: any LanguageModel) async throws {
        let recipeOutput = Output.object(
            ReadmeRecipe.self,
            name: "recipe",
            schema: .object([
                "title": .required(.string()),
                "ingredients": .required(.array(of: .string())),
            ])
        )
        let recipes = streamText(
            model: model,
            prompt: "Make a short pancake recipe.",
            output: recipeOutput
        )
        defer { recipes.cancel() }

        for try await event in recipes {
            switch event {
            case .partial(let snapshot):
                print(snapshot)
            case .finish(let result):
                print(result.output.title)
            default:
                break
            }
        }
    }

    static func schemaMacro() -> Output.Object<ReadmeBook> {
        let bookOutput = Output.object(ReadmeBook.self, name: "book", schema: ReadmeBook.aiSchema)
        return bookOutput
    }

    static func schemaDescription() -> Schema {
        let schema: Schema = .object([
            "name": .required(.string().describe("The person's full name.")),
            "due": .required(.string(format: .dateTime).describe("ISO-8601 due date.")),
        ])
        return schema
    }

    static func toolsAndAgents(model: any LanguageModel) async throws {
        let airport = tool(
            "lookup_airport",
            description: "Look up the city for SFO or JFK.",
            input: ReadmeAirportInput.self,
            schema: .object(["code": .required(.string(allowed: ["SFO", "JFK"]))])
        ) { input, _ in
            ReadmeAirport(city: input.code == "SFO" ? "San Francisco" : "New York")
        }

        let agent = try ToolLoopAgent(
            model: model,
            tools: [airport],
            instructions: "Use lookup_airport for airport questions.",
            stopWhen: .stepCount(4)
        )
        let reply = try await agent.generate(prompt: "Which city does SFO serve?")
        print(reply.text)
    }

    static func toolStreaming(agent: ToolLoopAgent) async throws {
        let run = agent.stream(prompt: "Which city does SFO serve?")
        defer { run.cancel() }

        for try await event in run {
            switch event {
            case .stepStarted(let number):
                print("Step", number)
            case .toolInputStarted(let started):
                print("Preparing", started.name)
            case .toolInputDelta(let delta):
                print(delta.delta, terminator: "")
            case .toolCall(let call):
                print("Requested:", call.name)
            case .toolResult(let result):
                print("Tool completed:", result.callID, "failed:", result.isError)
            case .stepFinished(let step):
                print("Step finished:", step.finishReason)
            case .textDelta(let text):
                print(text, terminator: "")
            case .finish(let result):
                print("\n", result.finishReason, result.usage)
            default:
                break
            }
        }
    }

    static func stopConditions(model: any LanguageModel) throws -> ToolLoopAgent {
        struct DocumentedTool: Codable, Sendable { let text: String }

        let summarizer = tool(
            "summarize",
            description: "Summarize one document.",
            input: DocumentedTool.self,
            schema: .object(["text": .required(.string())])
        ) { input, _ in
            input.text.split(separator: " ").prefix(12).joined(separator: " ")
        }

        let strictAgent = try ToolLoopAgent(
            model: model,
            tools: [summarizer],
            stopWhen: .any([
                .stepCount(5),
                .custom { snapshot in snapshot.totalToolProposals >= 3 },
            ])
        )
        return strictAgent
    }

    static func providersOpenAI(serverAPIKey: String) {
        let openAI = OpenAIProvider(apiKey: serverAPIKey)
        let responsesModel = openAI.responses("gpt-4.1")
        let chatModel = openAI.chat("gpt-4.1")
        let embeddingModel = openAI.embedding("text-embedding-3-small")
        print(responsesModel.identity, chatModel.identity, embeddingModel.identity)
    }

    static func compatibleServers() throws {
        let local = try OpenAICompatibleProvider(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!
        ).chat("llama3.2")

        let capableLocal = try OpenAICompatibleProvider(
            baseURL: URL(string: "http://127.0.0.1:1234/v1")!,
            capabilities: OpenAICompatibleCapabilities(
                tools: true,
                structuredOutput: true,
                streamedUsage: true
            )
        ).chat("qwen2.5-7b-instruct")
        print(local.identity, capableLocal.identity)
    }

    static func anthropic(anthropicKey: String) async throws {
        let claude = AnthropicProvider(apiKey: anthropicKey).model("claude-sonnet-4-5")
        let claudeAnswer = try await generateText(model: claude, prompt: "Explain actors in one sentence.")
        print(claudeAnswer.text)
    }

    static func appleText() async throws {
        #if canImport(SwiftAgentKitApple)
        if #available(iOS 26, macOS 26, *) {
            let onDevice = try AppleFoundationModelsProvider().onDevice()
            let localAnswer = try await generateText(
                model: onDevice,
                prompt: "Write a title for a note about Swift concurrency."
            )
            print(localAnswer.text)
        }
        #endif
    }

    static func appleTools(airport: Tool) async throws {
        #if canImport(SwiftAgentKitApple)
        if #available(iOS 26, macOS 26, *) {
            let onDevice = try AppleFoundationModelsProvider().onDevice(maxToolCalls: 8)
            let localReply = try await generateText(
                model: onDevice,
                prompt: "Which city does SFO serve?",
                tools: [airport]
            )
            print(localReply.text)
        }
        #endif
    }

    static func embeddings(openAI: OpenAIProvider) async throws {
        let embeddings = openAI.embedding("text-embedding-3-small")
        let saved = try await embedMany(
            model: embeddings,
            values: ["Swift concurrency", "SwiftUI observation"]
        )
        let query = try await embed(model: embeddings, value: "Sendable types")
        print(saved.embeddings.count, query.embedding.count)
    }

    static func runtime(model: any LanguageModel) async throws {
        let runtime = AIRuntime(
            retry: .exponential(maxRetries: 2),
            timeout: .seconds(60),
            middleware: [.transformRequest { request in
                var request = request
                request.maxOutputTokens = 400
                return request
            }],
            telemetry: { event in
                print("AI \(event.name), run \(event.runID), status \(event.status?.rawValue ?? "n/a")")
            }
        )
        let concise = try await generateText(model: model, prompt: "Define SSE.", runtime: runtime)
        print(concise.text)
    }

    static func registry(
        model: any LanguageModel,
        claude: any LanguageModel,
        local: any LanguageModel
    ) throws -> any LanguageModel {
        let models = ModelRegistry(languageModels: [
            "writing": model,
            "analysis": claude,
            "local": local,
        ])
        let selected = try models.languageModel(named: "local")
        return selected
    }

    static func mockTesting() async throws {
        let mock = MockLanguageModel(replies: [
            .step(ModelStep(text: "Blue skies come from Rayleigh scattering."))
        ])
        let mockReply = try await generateText(model: mock, prompt: "Why is the sky blue?")
        print(mockReply.text)
    }
}

#if canImport(SwiftUI) && canImport(SwiftAgentKitUI)
struct ReadmeContentView: View {
    @State private var chat = ChatModel()
    let model: any LanguageModel

    var body: some View {
        ChatView(chat: chat, model: model, instructions: "Answer in two short sentences.")
    }
}
#endif

@Suite("README snippets")
struct ReadmeSnippetsTests {
    @Test func offlineSnippetRunsAgainstScriptedModel() async throws {
        let mock = MockLanguageModel(replies: [
            .step(ModelStep(text: #"{"title":"Swift","chapters":["Intro"],"published":null}"#))
        ])
        let output = ReadmeSnippets.schemaMacro()
        let result = try await generateText(
            model: mock,
            prompt: "Make a short book entry.",
            output: output
        )
        #expect(result.output.title == "Swift")
        #expect(result.output.chapters == ["Intro"])
        #expect(result.output.published == nil)
        let description = ReadmeSnippets.schemaDescription()
        #expect(description.schemaDescription == nil)
        #expect(description.jsonSchema["properties"]?["due"]?["format"] == .string("date-time"))
        try await ReadmeSnippets.mockTesting()
    }
}
