import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("Schema")
struct SchemaTests {
    @Test func validatesStrings() throws {
        let schema: Schema = .string(allowed: ["SFO", "JFK"], minLength: 3, maxLength: 3)
        #expect(try schema.validate(.string("SFO")).isEmpty)
        let issues = try schema.validate(.string("LAX"))
        #expect(issues.count == 1)
        #expect(issues.first?.code == .notAllowed)
        #expect(issues.first?.pointer == "")

        let long = try Schema.string(maxLength: 2).validate(.string("abc"))
        #expect(long.first?.code == .maxLength(2))
        let short = try Schema.string(minLength: 2).validate(.string("a"))
        #expect(short.first?.code == .minLength(2))
        let mismatch = try Schema.string().validate(.number(1))
        #expect(mismatch.first?.code == .typeMismatch(expected: "string", actual: "number"))
    }

    @Test func validatesBooleansNumbersAndIntegers() throws {
        #expect(try Schema.boolean.validate(.bool(true)).isEmpty)
        #expect(try Schema.boolean.validate(.string("true")).first?.code == .typeMismatch(expected: "boolean", actual: "string"))

        let numberSchema: Schema = .number(minimum: 0, maximum: 10)
        #expect(try numberSchema.validate(.number(0)).isEmpty)
        #expect(try numberSchema.validate(.number(10)).isEmpty)
        #expect(try numberSchema.validate(.number(-1)).first?.code == .minimum(0))
        #expect(try numberSchema.validate(.number(11)).first?.code == .maximum(10))
        #expect(try numberSchema.validate(.number(.nan)).first?.code == .nonFiniteNumber)
        #expect(try numberSchema.validate(.number(.infinity)).first?.code == .nonFiniteNumber)

        let integerSchema: Schema = .integer(minimum: 1, maximum: 5)
        #expect(try integerSchema.validate(.number(3)).isEmpty)
        #expect(try integerSchema.validate(.number(1.5)).first?.code == .typeMismatch(expected: "integer", actual: "number"))
        #expect(try integerSchema.validate(.number(0)).first?.code == .minimum(1))
        #expect(try integerSchema.validate(.number(6)).first?.code == .maximum(5))
        #expect(try integerSchema.validate(.string("3")).first?.code == .typeMismatch(expected: "integer", actual: "string"))
    }

    @Test func validatesArraysWithPrecisePointers() throws {
        let schema: Schema = .array(of: .object(["name": .required(.string())]), minItems: 1, maxItems: 2)
        #expect(try schema.validate(.array([.object(["name": .string("a")])])).isEmpty)
        #expect(try schema.validate(.array([])).first?.code == .minItems(1))
        #expect(try schema.validate(.array([
            .object(["name": .string("a")]),
            .object(["name": .string("b")]),
            .object(["name": .string("c")]),
        ])).first?.code == .maxItems(2))

        let nested = try schema.validate(.array([.object(["name": .number(1)])]))
        #expect(nested.first?.pointer == "/0/name")
        #expect(nested.first?.code == .typeMismatch(expected: "string", actual: "number"))
        #expect(try schema.validate(.string("x")).first?.code == .typeMismatch(expected: "array", actual: "string"))
    }

    @Test func validatesClosedObjectsOptionalNullableAndEscaping() throws {
        let schema: Schema = .object([
            "title": .required(.string()),
            "note": .optional(.string()),
            "tags": .optional(.array(of: .string())),
            "rating": .required(.nullable(.integer())),
            "a/b~c": .required(.boolean),
        ])
        let valid: JSONValue = .object([
            "title": .string("T"),
            "note": .null,
            "rating": .null,
            "a/b~c": .bool(true),
        ])
        #expect(try schema.validate(valid).isEmpty)

        let missing = try schema.validate(.object(["title": .string("T"), "a/b~c": .bool(true)]))
        #expect(missing.count == 1)
        #expect(missing.first?.pointer == "/rating")
        #expect(missing.first?.code == .required)

        let extra = try schema.validate(.object(["title": .string("T"), "rating": .number(1), "a/b~c": .bool(true), "extra": .null]))
        #expect(extra.first?.pointer == "/extra")
        #expect(extra.first?.code == .additionalProperty)

        let wrongNull = try schema.validate(.object(["title": .null, "rating": .number(1), "a/b~c": .bool(true)]))
        #expect(wrongNull.first?.pointer == "/title")
        #expect(wrongNull.first?.code == .typeMismatch(expected: "string", actual: "null"))

        let escaped = try schema.validate(.object(["title": .string("T"), "rating": .number(1), "a/b~c": .string("no")]))
        #expect(escaped.first?.pointer == "/a~1b~0c")
        #expect(escaped.first?.code == .typeMismatch(expected: "boolean", actual: "string"))
    }

    @Test func validateOrThrowCarriesIssues() async throws {
        let schema: Schema = .object(["a": .required(.string())])
        #expect(throws: Never.self) {
            try schema.validateOrThrow(.object(["a": .string("ok")]))
        }
        let error = await expectThrown { try schema.validateOrThrow(.object(["a": .number(2)])) }
        expectAIError(error, kind: .schema)
        if let aiError = error as? AIError {
            #expect(aiError.path == "/a")
            #expect(aiError.issues.count == 1)
            #expect(aiError.issues.first?.code == .typeMismatch(expected: "string", actual: "number"))
        }
    }

    @Test func rejectsInvalidSchemaDefinitions() async {
        let invalidSchemas: [Schema] = [
            .string(allowed: []),
            .string(allowed: ["a", "a"]),
            .string(minLength: -1),
            .string(maxLength: -1),
            .string(minLength: 4, maxLength: 2),
            .number(minimum: .nan),
            .number(maximum: .infinity),
            .number(minimum: 5, maximum: 1),
            .integer(minimum: 5, maximum: 1),
            .array(of: .string(), minItems: -1),
            .array(of: .string(), minItems: 1, maxItems: 0),
            .nullable(.nullable(.string())),
            .object(["bad": .required(.string(minLength: 3, maxLength: 1))]),
        ]
        for schema in invalidSchemas {
            let error = await expectThrown { try schema.validateSchema() }
            expectAIError(error, kind: .configuration)
        }
    }

    @Test func reportsSchemaPathForInvalidNestedSchema() async {
        let schema: Schema = .object(["a/b": .required(.string(minLength: 3, maxLength: 1))])
        let error = await expectThrown { try schema.validateSchema() }
        expectAIError(error, kind: .configuration)
        if let aiError = error as? AIError {
            #expect(aiError.path == "/properties/a~1b")
        }
    }

    @Test func lowersToJSONSchemaDocument() throws {
        let schema: Schema = .object([
            "name": .required(.string(minLength: 1)),
            "age": .optional(.integer(minimum: 0)),
            "tags": .required(.array(of: .string(allowed: ["a", "b"]), maxItems: 2)),
            "kind": .required(.nullable(.string())),
        ])
        let json = schema.jsonSchema
        #expect(json["type"] == .string("object"))
        #expect(json["additionalProperties"] == .bool(false))
        #expect(json["required"] == .array([.string("kind"), .string("name"), .string("tags")]))
        #expect(json["properties"]?["name"]?["minLength"] == .number(1))
        #expect(json["properties"]?["age"]?["type"] == .string("integer"))
        #expect(json["properties"]?["tags"]?["items"]?["enum"] == .array([.string("a"), .string("b")]))
        let anyOf = json["properties"]?["kind"]?["anyOf"]?.arrayValue
        #expect(anyOf?[1]["type"] == .string("null"))
    }

    @Test func optionalPropertyAllowsNullButMissingRequiredDoesNot() throws {
        let schema: Schema = .object(["optional": .optional(.string()), "requiredNullable": .required(.nullable(.string()))])
        #expect(try schema.validate(.object(["optional": .null, "requiredNullable": .null])).isEmpty)
        #expect(try schema.validate(.object(["requiredNullable": .null])).isEmpty)
        #expect(try schema.validate(.object(["optional": .string("x")])).first?.code == .required)
    }

    @Test func descriptionsAttachMetadataWithoutChangingValidation() throws {
        let schema: Schema = .string(allowed: ["a", "b"]).describe("A letter.")
        #expect(schema.schemaDescription == "A letter.")
        #expect(schema.underlyingSchema == .string(allowed: ["a", "b"]))
        #expect(try schema.validate(.string("a")).isEmpty)
        #expect(try schema.validate(.string("c")).first?.code == .notAllowed)
        #expect(schema.jsonSchema == .object([
            "type": .string("string"),
            "enum": .array([.string("a"), .string("b")]),
            "description": .string("A letter."),
        ]))
        let replaced = schema.describe("Replaced.")
        #expect(replaced.schemaDescription == "Replaced.")
        #expect(replaced.jsonSchema["description"] == .string("Replaced."))

        let object: Schema = .object([
            "name": .required(.string().describe("The name.")),
            "note": .optional(.string().describe("Optional note.")),
        ]).describe("A person.")
        let json = object.jsonSchema
        #expect(json["description"] == .string("A person."))
        #expect(json["properties"]?["name"]?["description"] == .string("The name."))
        #expect(json["properties"]?["note"]?["description"] == .string("Optional note."))
        #expect(try object.validate(.object(["name": .string("Ada")])).isEmpty)
        #expect(try object.validate(.object(["name": .string("Ada"), "note": .null])).isEmpty)
        let labeled: Schema = .object(["value": .required(.string().describe("Hero"))])
        #expect(try labeled.validate(.object(["value": .string("Ada")])).isEmpty)
    }

    @Test func dateTimeFormatValidatesISO8601StringsAndLowersToFormat() throws {
        let schema = Schema.string(format: .dateTime).describe("Creation time.")
        #expect(schema.jsonSchema == .object([
            "type": .string("string"),
            "format": .string("date-time"),
            "description": .string("Creation time."),
        ]))
        #expect(try schema.validate(.string("2026-12-15T09:30:00Z")).isEmpty)
        #expect(try schema.validate(.string("2026-12-15T09:30:00+02:00")).isEmpty)
        #expect(try schema.validate(.string("2026-12-15")).first?.code == .invalidFormat("date-time"))
        #expect(try schema.validate(.string("not-a-date")).first?.code == .invalidFormat("date-time"))
        #expect(try schema.validate(.number(1_700_000_000)).first?.code == .typeMismatch(expected: "string", actual: "number"))
        let nullable = Schema.nullable(.string(format: .dateTime))
        #expect(try nullable.validate(.null).isEmpty)
        #expect(try nullable.validate(.string("bad")).first?.code == .invalidFormat("date-time"))
    }
    @Test func exactIntegerAndBoundsRejectLossyLiterals() async throws {
        let integerSchema: Schema = .integer()
        #expect(try integerSchema.validate(.number(1)).isEmpty)
        let lossyInt = await expectThrown { try JSONValue(parsing: "1.0000000000000001") }
        expectAIError(lossyInt, kind: .invalidJSON)

        let unitRange: Schema = .number(minimum: 1, maximum: 1)
        #expect(try unitRange.validate(try JSONValue(parsing: "1")).isEmpty)
        let above = try JSONValue(parsing: "1.0000000000000002")
        #expect(try unitRange.validate(above).map(\.code) == [.maximum(1)])
        let below = try JSONValue(parsing: "0.9999999999999999")
        #expect(try unitRange.validate(below).map(\.code) == [.minimum(1)])
        let lossy = await expectThrown { try JSONValue(parsing: "1.0000000000000001") }
        expectAIError(lossy, kind: .invalidJSON)
    }

}
