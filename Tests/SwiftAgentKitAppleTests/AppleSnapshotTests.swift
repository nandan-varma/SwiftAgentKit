#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

@Suite struct AppleSnapshotFoldingTests {
    @Test func textReducerEmitsDeltasForPrefixExtensionsAndSnapshotsForRevisions() {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            var reducer = TextSnapshotReducer()
            #expect(reducer.consume("") == nil)
            #expect(reducer.consume("1 ") == .textDelta("1 "))
            #expect(reducer.consume("1 2 ") == .textDelta("2 "))
            #expect(reducer.consume("1 2 ") == nil)
            #expect(reducer.consume("1 2 3") == .textDelta("3"))
            #expect(reducer.consume("1 2 four") == .textSnapshot("1 2 four"))
            #expect(reducer.consume("1 2 four!") == .textDelta("!"))
        }
    }

    @Test func textReducerMatchesRecordedCumulativeSnapshots() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let snapshots = ["Simple", "Simple Pancakes", "Simple Pancakes!", "Simple Pancakes!"]
            var reducer = TextSnapshotReducer()
            var rebuilt = ""
            for snapshot in snapshots {
                if let event = reducer.consume(snapshot) {
                    switch event {
                    case .textDelta(let delta):
                        rebuilt += delta
                    case .textSnapshot(let text):
                        rebuilt = text
                    default:
                        Issue.record("Unexpected event kind.")
                    }
                }
            }
            #expect(rebuilt == "Simple Pancakes!")
        }
    }

    @Test func structuredReducerDeduplicatesAndEmitsSortedCompactJSON() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            var reducer = StructuredSnapshotReducer()
            let identity = AppleTestSupport.identity
            let first: JSONValue = .object(["title": .string("Simple")])
            let second: JSONValue = .object([
                "title": .string("Simple Pancakes"),
                "ingredients": .array([.string("flour")])
            ])
            #expect(try reducer.consume(first, identity: identity) == "{\"title\":\"Simple\"}")
            #expect(try reducer.consume(first, identity: identity) == nil)
            #expect(try reducer.consume(second, identity: identity) == "{\"ingredients\":[\"flour\"],\"title\":\"Simple Pancakes\"}")
            #expect(try reducer.consume(second, identity: identity) == nil)
        }
    }

    @Test func structuredSnapshotsFoldFromGeneratedContentFixtures() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let fixtures = [
                GeneratedContent(properties: ["title": "Simple"]),
                GeneratedContent(properties: ["title": "Simple Pancakes"]),
                GeneratedContent(properties: [
                    "title": "Simple Pancakes",
                    "ingredients": ["flour", "milk"]
                ]),
                GeneratedContent(properties: [
                    "title": "Simple Pancakes",
                    "ingredients": ["flour", "milk"],
                    "note": GeneratedContent(kind: .null)
                ])
            ]
            var reducer = StructuredSnapshotReducer()
            var emitted: [String] = []
            for fixture in fixtures {
                let value = try FoundationModelContent.jsonValue(from: fixture, identity: AppleTestSupport.identity)
                if let text = try reducer.consume(value, identity: AppleTestSupport.identity) {
                    emitted.append(text)
                }
            }
            #expect(emitted == [
                "{\"title\":\"Simple\"}",
                "{\"title\":\"Simple Pancakes\"}",
                "{\"ingredients\":[\"flour\",\"milk\"],\"title\":\"Simple Pancakes\"}",
                "{\"ingredients\":[\"flour\",\"milk\"],\"note\":null,\"title\":\"Simple Pancakes\"}"
            ])
        }
    }
}
#endif
