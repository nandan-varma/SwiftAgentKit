import Foundation
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitOpenAI

@Suite("OpenAI retry hints")
struct OpenAIRetryAfterTests {
    @Test func retryAfterParsingDiscardsHugeNonFiniteAndNegativeHintsWithoutTrapping() {
        #expect(openAIRetryAfter(from: HTTPHeaders(["retry-after": "2.5"])) == .milliseconds(2500))
        #expect(openAIRetryAfter(from: HTTPHeaders(["retry-after-ms": "1500"])) == .milliseconds(1500))
        #expect(openAIRetryAfter(from: HTTPHeaders(["retry-after-ms": "NaN", "retry-after": "1"])) == .seconds(1))
        for raw in [
            "1e30",
            "1e308",
            "1e20",
            "NaN",
            "nan",
            "Infinity",
            "inf",
            "-5",
            "-0.001",
            "not-a-number",
            "",
        ] {
            #expect(openAIRetryAfter(from: HTTPHeaders(["retry-after": raw])) == nil, "Expected nil for \(raw)")
            #expect(openAIRetryAfter(from: HTTPHeaders(["retry-after-ms": raw])) == nil, "Expected nil for ms \(raw)")
        }
    }
}
