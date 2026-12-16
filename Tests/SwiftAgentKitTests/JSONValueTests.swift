import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("JSONValue")
struct JSONValueTests {
    @Test func parsesPrimitivesAndContainers() throws {
        #expect(try JSONValue(parsing: "null") == .null)
        #expect(try JSONValue(parsing: "true") == .bool(true))
        #expect(try JSONValue(parsing: "false") == .bool(false))
        #expect(try JSONValue(parsing: "1.5") == .number(1.5))
        #expect(try JSONValue(parsing: "-42") == .number(-42))
        #expect(try JSONValue(parsing: "1e2") == .number(100))
        #expect(try JSONValue(parsing: "\"hi\"") == .string("hi"))
        #expect(try JSONValue(parsing: "[1, \"a\", null]") == .array([.number(1), .string("a"), .null]))
        let object = try JSONValue(parsing: " { \"a\" : 1 , \"b\" : [true] } ")
        #expect(object["a"] == .number(1))
        #expect(object["b"] == .array([.bool(true)]))
        #expect(object["missing"] == nil)
    }

    @Test func parsesEscapesAndSurrogatePairs() throws {
        let value = try JSONValue(parsing: #""line\nquote\"slash\\tab\t\u0041\uD83D\uDE00\u00e9""#)
        #expect(value == .string("line\nquote\"slash\\tab\tA😀é"))
    }

    @Test func rejectsDuplicateObjectKeys() async {
        let error = await expectThrown { try JSONValue(parsing: #"{"a":1,"a":2}"#) }
        expectAIError(error, kind: .invalidJSON)
    }

    @Test func rejectsMalformedJSON() async {
        let malformed = [
            "",
            "01",
            "-",
            "1.",
            "1e",
            "+1",
            "NaN",
            "Infinity",
            "[1,]",
            #"{"a":1,}"#,
            #"{"a" 1}"#,
            #"{a:1}"#,
            "true false",
            "\"unterminated",
            "\"bad \\q escape\"",
            "\"\\uD800\"",
            "\"\\uDC00\"",
            "\"control \u{01}\"",
        ]
        for input in malformed {
            let error = await expectThrown { try JSONValue(parsing: input) }
            expectAIError(error, kind: .invalidJSON)
        }
    }

    @Test func rejectsInvalidUTF8InString() async {
        let bytes: [UInt8] = [0x22, 0xFF, 0x22]
        let error = await expectThrown { try JSONValue(parsing: Data(bytes)) }
        expectAIError(error, kind: .invalidJSON)
    }

    @Test func rejectsLossyDecimalTokensAndPreservesExactValues() async throws {
        for token in [
            "1.0000000000000001",
            "-1.0000000000000001",
            "0.10000000000000001",
            "0.30000000000000005",
            "1e999999",
        ] {
            let error = await expectThrown { try JSONValue(parsing: token) }
            expectAIError(error, kind: .invalidJSON)
        }
        #expect(try JSONValue(parsing: "0.1") == .number(0.1))
        #expect(try JSONValue(parsing: "0.30000000000000004") == .number(0.30000000000000004))
        #expect(try JSONValue(parsing: "1.0000000000000002") == .number(1.0000000000000002))
        #expect(try JSONValue(parsing: "1.2300") == .number(1.23))
        #expect(try JSONValue(parsing: "-0") == .number(-0.0))
        let exactTenth = "0.1000000000000000055511151231257827021181583404541015625"
        #expect(try JSONValue(parsing: exactTenth) == .number(0.1))
    }

    @Test func rejectsUnsupportedNumericRanges() async throws {
        let big = await expectThrown { try JSONValue(parsing: "9007199254740992") }
        expectAIError(big, kind: .invalidJSON)
        let huge = await expectThrown { try JSONValue(parsing: "1e400") }
        expectAIError(huge, kind: .invalidJSON)
        let precision = await expectThrown { try JSONValue(parsing: "1e300") }
        expectAIError(precision, kind: .invalidJSON)
        #expect(try JSONValue(parsing: "9007199254740991") == .number(9_007_199_254_740_991))
    }

    @Test func enforcesSizeAndDepthLimits() async throws {
        let sizeError = await expectThrown {
            try JSONValue(parsing: "[1,2,3]", limits: JSONParsingLimits(maxBytes: 4, maxDepth: 4))
        }
        expectAIError(sizeError, kind: .invalidJSON)

        let deepError = await expectThrown {
            try JSONValue(parsing: "[[[1]]]", limits: JSONParsingLimits(maxBytes: 100, maxDepth: 2))
        }
        expectAIError(deepError, kind: .invalidJSON)

        #expect(try JSONValue(parsing: "[[1]]", limits: JSONParsingLimits(maxBytes: 100, maxDepth: 2)) == .array([.array([.number(1)])]))
    }

    @Test func encodesCompactJSONAndEscapes() throws {
        let value: JSONValue = .object([
            "b": .array([.number(1), .number(1.5), .bool(true), .null]),
            "a": .string("quote\"\n\t\u{01}é"),
        ])
        let encoded = try value.encodedString(sortedKeys: true)
        #expect(encoded == #"{"a":"quote\"\n\t\u0001é","b":[1,1.5,true,null]}"#)
        #expect(try JSONValue(parsing: encoded) == value)
    }

    @Test func encodingRejectsNonFiniteAndOutOfRangeNumbers() async {
        let nan = await expectThrown { try JSONValue.number(.nan).encodedString() }
        expectAIError(nan, kind: .invalidJSON)
        let infinite = await expectThrown { try JSONValue.number(.infinity).encodedData() }
        expectAIError(infinite, kind: .invalidJSON)
        let huge = await expectThrown { try JSONValue.number(1e20).encodedString() }
        expectAIError(huge, kind: .invalidJSON)
    }

    @Test func codableRoundTripsAsStandardJSON() throws {
        let original: JSONValue = .object([
            "text": .string("hello"),
            "count": .number(3),
            "ok": .bool(true),
            "items": .array([.null, .number(2.5)]),
        ])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        #expect(decoded == original)
        let standard = try JSONValue(parsing: data)
        #expect(standard == original)
    }

    @Test func accessorsWork() {
        #expect(JSONValue.string("x").stringValue == "x")
        #expect(JSONValue.bool(false).boolValue == false)
        #expect(JSONValue.number(2.5).numberValue == 2.5)
        #expect(JSONValue.number(2).integerValue == 2)
        #expect(JSONValue.number(2.5).integerValue == nil)
        #expect(JSONValue.array([.null]).arrayValue == [.null])
        #expect(JSONValue.object(["k": .bool(true)]).objectValue?["k"] == .bool(true))
        #expect(JSONValue.number(3).typeName == "number")
    }
}

@Suite("PartialJSONScanner")
struct PartialJSONScannerTests {
    @Test func emitsCompleteObjectMembersIncrementally() throws {
        var scanner = PartialJSONScanner()
        #expect(scanner.append("{\"title\": \"Panca") == nil)
        let first = scanner.append("kes\", \"ingredients\": [\"flour\"")
        #expect(first == .object(["title": .string("Pancakes")]))
        let second = scanner.append(", \"milk\"], \"steps\": {\"count\": 2")
        #expect(second == .object(["title": .string("Pancakes"), "ingredients": .array([.string("flour"), .string("milk")])]))
        let third = scanner.append("}}")
        #expect(third == .object([
            "title": .string("Pancakes"),
            "ingredients": .array([.string("flour"), .string("milk")]),
            "steps": .object(["count": .number(2)]),
        ]))
    }

    @Test func handlesBracesQuotesEscapesAndColonsInsideStrings() throws {
        var scanner = PartialJSONScanner()
        #expect(scanner.append("{\"a\": \"brace } [ \\\" quote") == nil)
        let snapshot = scanner.append(" \\\\ end\", \"b\": 1}")
        #expect(snapshot == .object(["a": .string("brace } [ \" quote \\ end"), "b": .number(1)]))
    }

    @Test func handlesUTF8CharactersSplitAcrossDeltas() throws {
        var scanner = PartialJSONScanner()
        #expect(scanner.append("{\"emoji\": \"😀") == nil)
        let snapshot = scanner.append(" café\", \"n\": 1}")
        #expect(snapshot?["emoji"] == .string("😀 café"))
        #expect(snapshot?["n"] == .number(1))
    }

    @Test func emitsArrayElementsAndRootStrings() throws {
        var arrayScanner = PartialJSONScanner()
        #expect(arrayScanner.append("[{\"a\": 1") == nil)
        #expect(arrayScanner.append("}, \"x") == .array([.object(["a": .number(1)])]))
        #expect(arrayScanner.append("\", 3]") == .array([.object(["a": .number(1)]), .string("x"), .number(3)]))

        var stringScanner = PartialJSONScanner()
        #expect(stringScanner.append("\"snak") == nil)
        #expect(stringScanner.append("e\"") == .string("snake"))
    }

    @Test func skipsInvalidCompletedValuesAndResetsOnSnapshot() throws {
        var scanner = PartialJSONScanner()
        #expect(scanner.append("{\"a\": 01") == nil)
        let snapshot = scanner.append(#", "b": 2}"#)
        #expect(snapshot == .object(["b": .number(2)]))

        var resetScanner = PartialJSONScanner()
        #expect(resetScanner.append("{\"a\": 1") == nil)
        let reset = resetScanner.reset(to: "{\"a\": 1, \"b\": 2}")
        #expect(reset == .object(["a": .number(1), "b": .number(2)]))
    }
}