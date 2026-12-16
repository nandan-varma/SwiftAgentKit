import ExampleSupport
import Foundation
import SwiftAgentKit

/// Runs every headline feature offline against a scripted mock model, with no API key.
@main
struct BasicExample {
    static func main() async throws {
        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                text: "The sky looks blue because air scatters shorter blue wavelengths of sunlight more than red ones."
            )),
            .step(ModelStep(
                text: "Structured concurrency\nCancellation\nClear ownership"
            )),
            .step(ModelStep(
                parts: [
                    .text("Let me look that up. "),
                    .toolCall(ToolCall(
                        callID: "call_example_1",
                        name: "lookup_airport",
                        arguments: .object(["code": .string("SFO")])
                    )),
                ],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "SFO serves San Francisco.")),
            .step(ModelStep(
                text: "{\"title\":\"Quick Pancakes\",\"ingredients\":[\"flour\",\"egg\",\"milk\"]}"
            )),
        ])

        try await runDemo(model: model, providerName: "Mock (offline)")
    }
}
