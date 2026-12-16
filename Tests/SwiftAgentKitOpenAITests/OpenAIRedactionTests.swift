import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

private func dumpText(_ value: Any) -> String {
    var output = ""
    dump(value, to: &output)
    return output
}

private func expectRedacted(_ value: Any, sentinels: [String], sourceLocation: SourceLocation = #_sourceLocation) {
    let rendered = [
        String(describing: value),
        String(reflecting: value),
        dumpText(value),
    ]
    for sentinel in sentinels {
        for text in rendered {
            #expect(!text.contains(sentinel), "Expected redacted output for \(type(of: value)) not to contain '\(sentinel)'.", sourceLocation: sourceLocation)
        }
    }
}

@Suite("OpenAI credential redaction")
struct OpenAIRedactionTests {
    @Test func providerModelAndClientDescriptionsReflectionAndDumpOmitCredentials() throws {
        let apiKey = "sk-SENTINEL-OPENAI-KEY-12345"
        let organization = "org-SENTINEL-123"
        let project = "proj-SENTINEL-456"
        let headerSecret = "header-SENTINEL-VALUE-789"
        let transport = RecordingTransport(stubs: [])

        let provider = OpenAIProvider(
            apiKey: apiKey,
            organization: organization,
            project: project,
            transport: transport
        )
        let compatible = try OpenAICompatibleProvider(
            baseURL: URL(string: "https://compatible.example/v1")!,
            apiKey: apiKey,
            headers: HTTPHeaders(["X-Custom-Secret": headerSecret]),
            transport: transport
        )
        let chat = provider.chat("gpt-4o-mini")
        let responses = provider.responses("gpt-4.1")
        let embedding = provider.embedding("text-embedding-3-small")
        let client = OpenAIClient(
            baseURL: OpenAIProvider.defaultBaseURL,
            apiKey: apiKey,
            organization: organization,
            project: project,
            customHeaders: HTTPHeaders(["X-Custom-Secret": headerSecret]),
            streamLimits: .default,
            transport: transport,
            providerID: OpenAIProvider.openAIProviderID,
            requiresAPIKey: true,
            allowsCleartextHTTP: false
        )
        let sentinels = [apiKey, organization, project, headerSecret]

        expectRedacted(provider, sentinels: sentinels)
        expectRedacted(compatible, sentinels: sentinels)
        expectRedacted(compatible.chat("llama3.2"), sentinels: sentinels)
        expectRedacted(chat, sentinels: sentinels)
        expectRedacted(responses, sentinels: sentinels)
        expectRedacted(embedding, sentinels: sentinels)
        expectRedacted(client, sentinels: sentinels)

        #expect(Mirror(reflecting: provider).children.isEmpty)
        #expect(Mirror(reflecting: compatible).children.isEmpty)
        #expect(Mirror(reflecting: chat).children.isEmpty)
        #expect(Mirror(reflecting: responses).children.isEmpty)
        #expect(Mirror(reflecting: embedding).children.isEmpty)
        #expect(Mirror(reflecting: client).children.isEmpty)
    }
}
