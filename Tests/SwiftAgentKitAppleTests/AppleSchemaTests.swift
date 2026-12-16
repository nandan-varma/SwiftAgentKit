#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

@Suite struct AppleSchemaLoweringTests {
    @Test func lowersSupportedObjectSchemaToGuidedGenerationFixture() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string(allowed: ["pancakes", "waffles"])),
                "servings": .required(.integer(minimum: 1, maximum: 6)),
                "rating": .required(.number(minimum: 0, maximum: 5)),
                "isQuick": .required(.boolean),
                "ingredients": .required(.array(of: .string(), minItems: 1, maxItems: 5)),
                "note": .optional(.string())
            ])
            let lowered = try FoundationModelSchemaLowering.lower(
                schema,
                name: "recipe",
                identity: AppleTestSupport.identity
            )
            let json = try AppleTestSupport.schemaJSON(lowered)
            #expect(json["title"] as? String == "Recipe")
            #expect(json["type"] as? String == "object")
            #expect(json["additionalProperties"] as? Bool == false)
            let required = try #require(json["required"] as? [String])
            #expect(Set(required) == ["title", "servings", "rating", "isQuick", "ingredients"])
            let properties = try #require(json["properties"] as? [String: Any])
            let title = try #require(properties["title"] as? [String: Any])
            #expect(title["type"] as? String == "string")
            #expect(title["enum"] as? [String] == ["pancakes", "waffles"])
            let servings = try #require(properties["servings"] as? [String: Any])
            #expect(servings["type"] as? String == "integer")
            #expect((servings["minimum"] as? NSNumber)?.intValue == 1)
            #expect((servings["maximum"] as? NSNumber)?.intValue == 6)
            let rating = try #require(properties["rating"] as? [String: Any])
            #expect(rating["type"] as? String == "number")
            #expect((rating["minimum"] as? NSNumber)?.doubleValue == 0)
            #expect((rating["maximum"] as? NSNumber)?.doubleValue == 5)
            let quick = try #require(properties["isQuick"] as? [String: Any])
            #expect(quick["type"] as? String == "boolean")
            let ingredients = try #require(properties["ingredients"] as? [String: Any])
            #expect(ingredients["type"] as? String == "array")
            #expect((ingredients["minItems"] as? NSNumber)?.intValue == 1)
            #expect((ingredients["maxItems"] as? NSNumber)?.intValue == 5)
            let items = try #require(ingredients["items"] as? [String: Any])
            #expect(items["type"] as? String == "string")
            let note = try #require(properties["note"] as? [String: Any])
            #expect(note["type"] as? String == "string")
        }
    }

    @Test func lowersNestedObjectsAndArrayElementsIntoNamedDefinitions() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "steps": .required(.array(of: .object([
                    "text": .required(.string()),
                    "minutes": .optional(.integer())
                ]), minItems: 1))
            ])
            let lowered = try FoundationModelSchemaLowering.lower(
                schema,
                name: "recipe book v2!",
                identity: AppleTestSupport.identity
            )
            let json = try AppleTestSupport.schemaJSON(lowered)
            #expect(json["title"] as? String == "RecipeBookV2")
            let definitions = try #require(json["$defs"] as? [String: Any])
            let stepSchema = try #require(definitions["RecipeBookV2StepsItem"] as? [String: Any])
            #expect(stepSchema["title"] as? String == "RecipeBookV2StepsItem")
            #expect(stepSchema["required"] as? [String] == ["text"])
            let stepProperties = try #require(stepSchema["properties"] as? [String: Any])
            #expect(Set(stepProperties.keys) == ["text", "minutes"])
        }
    }

    @Test func lowersNullableSchemaOn26_4OrNewer() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "nickname": .required(.nullable(.string()))
            ])
            #if compiler(>=6.4)
            if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
                let lowered = try FoundationModelSchemaLowering.lower(schema, name: "profile", identity: AppleTestSupport.identity)
                let json = try AppleTestSupport.schemaJSON(lowered)
                let definitions = try #require(json["$defs"] as? [String: Any])
                let nullable = try #require(definitions["NullableProfileNickname"] as? [String: Any])
                let choices = try #require(nullable["anyOf"] as? [[String: Any]])
                #expect(choices.count == 2)
                #expect(choices.contains { $0["type"] as? String == "null" })
                #expect(choices.contains { $0["type"] as? String == "string" })
                let required = try #require(json["required"] as? [String])
                #expect(required == ["nickname"])
                return
            }
            #endif
            let error = try await AppleTestSupport.requireAIError {
                try FoundationModelSchemaLowering.lower(schema, name: "profile", identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .unsupportedCapability)
            #expect(error.path == "/nickname")
        }
    }

    @Test func rejectsStringLengthConstraintsWithKeywordAndPointer() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "title": .required(.string()),
                "bio": .required(.string(minLength: 3, maxLength: 20))
            ])
            let error = try await AppleTestSupport.requireAIError {
                try FoundationModelSchemaLowering.lower(schema, name: "profile", identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .unsupportedCapability)
            #expect(error.path == "/bio")
            #expect(error.message.contains("minLength"))
            #expect(error.message.contains("/bio"))
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")

            let maxOnly: Schema = .array(of: .string(maxLength: 4))
            let maxError = try await AppleTestSupport.requireAIError {
                try FoundationModelSchemaLowering.lower(maxOnly, name: nil, identity: AppleTestSupport.identity)
            }
            #expect(maxError.kind == .unsupportedCapability)
            #expect(maxError.path == "/items")
            #expect(maxError.message.contains("maxLength"))
        }
    }

    @Test func rejectsInvalidSchemaDefinitionWithContext() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let invalid: Schema = .object([
                "count": .required(.integer(minimum: 5, maximum: 2))
            ])
            let error = try await AppleTestSupport.requireAIError {
                try FoundationModelSchemaLowering.lower(invalid, name: "broken", identity: AppleTestSupport.identity)
            }
            #expect(error.kind == .configuration)
            #expect(error.providerID == "apple")
            #expect(error.modelID == "foundation-models")
        }
    }

    @Test func lowersRootArrayAndEnumerationSchemas() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let array = try FoundationModelSchemaLowering.lower(
                .array(of: .string(allowed: ["red", "green"])),
                name: "colors",
                identity: AppleTestSupport.identity
            )
            let arrayJSON = try AppleTestSupport.schemaJSON(array)
            #expect(arrayJSON["type"] as? String == "array")
            let items = try #require(arrayJSON["items"] as? [String: Any])
            #expect(items["enum"] as? [String] == ["red", "green"])

            let enumeration = try FoundationModelSchemaLowering.lower(
                .string(allowed: ["low", "high"]),
                name: "priority",
                identity: AppleTestSupport.identity
            )
            let enumJSON = try AppleTestSupport.schemaJSON(enumeration)
            #expect(enumJSON["type"] as? String == "string")
            #expect(enumJSON["enum"] as? [String] == ["low", "high"])
        }
    }

    @Test func generatesUniqueSchemaNamesForRepeatedPropertyKeysAndNullableSiblings() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "first": .required(.object([
                    "item": .required(.object(["name": .required(.string())]))
                ])),
                "second": .required(.object([
                    "item": .required(.object(["name": .required(.string())]))
                ]))
            ])
            #if compiler(>=6.4)
            if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
                let lowered = try FoundationModelSchemaLowering.lower(schema, name: "container", identity: AppleTestSupport.identity)
                let json = try AppleTestSupport.schemaJSON(lowered)
                let definitions = try #require(json["$defs"] as? [String: Any])
                #expect(definitions.keys.contains("ContainerFirstItem"))
                #expect(definitions.keys.contains("ContainerSecondItem"))
            }
            #endif
        }
    }
}

@Suite struct AppleGeneratedContentTests {
    @Test func convertsNestedStructuresArraysAndNullsToJSONValue() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let content = GeneratedContent(properties: [
                "name": "Ada",
                "age": 36,
                "active": true,
                "nickname": GeneratedContent(kind: .null),
                "tags": ["swift", "ios"],
                "profile": GeneratedContent(properties: [
                    "score": 4.5,
                    "city": "London"
                ])
            ])
            let value = try FoundationModelContent.jsonValue(from: content, identity: AppleTestSupport.identity)
            let text = try FoundationModelContent.encode(value, identity: AppleTestSupport.identity)
            #expect(text == "{\"active\":true,\"age\":36,\"name\":\"Ada\",\"nickname\":null,\"profile\":{\"city\":\"London\",\"score\":4.5},\"tags\":[\"swift\",\"ios\"]}")
            let json = try JSONValue(parsing: text)
            #expect(json.objectValue?["name"] == .string("Ada"))
            #expect(json.objectValue?["nickname"] == .null)
            #expect(json.objectValue?["profile"]?.objectValue?["city"] == .string("London"))
            #expect(json.objectValue?["tags"] == .array([.string("swift"), .string("ios")]))
        }
    }

    @Test func includesOrderedAndRemainingStructureKeys() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let content = GeneratedContent(kind: .structure(
                properties: ["b": GeneratedContent("B"), "a": GeneratedContent("A")],
                orderedKeys: ["b", "a", "missing"]
            ))
            let value = try FoundationModelContent.jsonValue(from: content, identity: AppleTestSupport.identity)
            let text = try FoundationModelContent.encode(value, identity: AppleTestSupport.identity)
            #expect(text == "{\"a\":\"A\",\"b\":\"B\"}")
        }
    }

    @Test func partialSnapshotConvertsAndEncodesSortedKeys() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let partial = GeneratedContent(properties: [
                "title": "Simple",
                "ingredients": ["flour"]
            ])
            let text = try FoundationModelContent.jsonText(from: partial, identity: AppleTestSupport.identity)
            #expect(text == "{\"ingredients\":[\"flour\"],\"title\":\"Simple\"}")
        }
    }

    @Test func rejectsNonFiniteAndOutOfRangeNumbers() async throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let infinite = GeneratedContent(kind: .number(.infinity))
            let infiniteError = try await AppleTestSupport.requireAIError {
                try FoundationModelContent.jsonValue(from: infinite, identity: AppleTestSupport.identity)
            }
            #expect(infiniteError.kind == .malformedProtocol)
            #expect(infiniteError.providerID == "apple")

            let huge = GeneratedContent(kind: .number(9_007_199_254_740_992))
            let hugeError = try await AppleTestSupport.requireAIError {
                try FoundationModelContent.jsonValue(from: huge, identity: AppleTestSupport.identity)
            }
            #expect(hugeError.kind == .malformedProtocol)
        }
    }

    @Test func lowersDescriptionsAndDateTimeFormat() throws {
        if #available(macOS 26.0, iOS 26.0, visionOS 26.0, *) {
            let schema: Schema = .object([
                "due": .required(.string(format: .dateTime).describe("When it is due.")),
                "note": .optional(.string().describe("Optional note.")),
            ]).describe("A task.")
            let lowered = try FoundationModelSchemaLowering.lower(
                schema,
                name: "task",
                identity: AppleTestSupport.identity
            )
            let json = try AppleTestSupport.schemaJSON(lowered)
            #expect(json["description"] as? String == "A task.")
            let properties = try #require(json["properties"] as? [String: Any])
            let due = try #require(properties["due"] as? [String: Any])
            #expect(due["type"] as? String == "string")
            #expect(due["description"] as? String == "When it is due.")
            let pattern = try #require(due["pattern"] as? String)
            #expect(pattern.contains("T"))
            let note = try #require(properties["note"] as? [String: Any])
            #expect(note["type"] as? String == "string")
            #expect(note["description"] as? String == "Optional note.")
        }
    }
}
#endif
