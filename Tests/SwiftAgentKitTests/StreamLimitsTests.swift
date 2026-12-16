import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("Stream limits")
struct StreamLimitsTests {
    @Test func defaultStreamLimitIsConfigurableAndBudgetIsCumulative() throws {
        #expect(StreamLimits.default.maxStepBytes == 8_388_608)
        var budget = StreamByteBudget(limit: 6)
        try budget.consume("abc", providerID: "p", modelID: "m")
        try budget.consume("def", providerID: "p", modelID: "m")
        #expect(budget.usedBytes == 6)
        let error = #expect(throws: AIError.self) {
            try budget.consume("g", providerID: "p", modelID: "m", requestID: "r1")
        }
        let aiError = try #require(error)
        #expect(aiError.kind == .streamCapacity)
        #expect(aiError.providerID == "p")
        #expect(aiError.modelID == "m")
        #expect(aiError.requestID == "r1")
    }
}
