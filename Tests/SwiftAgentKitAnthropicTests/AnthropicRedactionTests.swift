import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitAnthropic

private func dumpText(_ value: Any) -> String {
    var output = ""
    dump(value, to: &output)
    return output
}

private func expectRedacted(_ value: Any, sentinel: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let rendered = [
        String(describing: value),
        String(reflecting: value),
        dumpText(value),
    ]
    for text in rendered {
        #expect(!text.contains(sentinel), "Expected redacted output for \(type(of: value)) not to contain the API key.", sourceLocation: sourceLocation)
    }
}

@Suite("Anthropic credential redaction")
struct AnthropicRedactionTests {
    @Test func configurationProviderAndModelDescriptionsReflectionAndDumpOmitAPIKey() {
        let apiKey = "sk-ant-SENTINEL-KEY-12345"
        let transport = MockTransport()
        let configuration = AnthropicConfiguration(
            apiKey: apiKey,
            baseURL: AnthropicProvider.defaultBaseURL,
            apiVersion: AnthropicProvider.defaultAPIVersion,
            maxOutputTokens: 4096,
            strictTools: true,
            sseLimits: .default,
            streamLimits: .default,
            transport: transport
        )
        let provider = AnthropicProvider(apiKey: apiKey, transport: transport)
        let model = provider.model("claude-sonnet-4-5")

        expectRedacted(configuration, sentinel: apiKey)
        expectRedacted(provider, sentinel: apiKey)
        expectRedacted(model, sentinel: apiKey)

        #expect(Mirror(reflecting: configuration).children.isEmpty)
        #expect(Mirror(reflecting: provider).children.isEmpty)
        #expect(Mirror(reflecting: model).children.isEmpty)
    }
}
