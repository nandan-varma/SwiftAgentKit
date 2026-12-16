import Foundation
import SwiftAgentKitAnthropic
import Testing

@Suite("Anthropic module surface")
struct AnthropicModuleSurfaceTests {
    @Test("Design example constructs provider and model with only the Anthropic module imported")
    func designExampleCompiles() {
        let claude = AnthropicProvider(apiKey: "test-key").model("claude-sonnet-4-5")
        #expect(String(describing: claude).isEmpty == false)
        #expect(String(describing: AnthropicProvider(apiKey: "test-key")).isEmpty == false)
    }
}
