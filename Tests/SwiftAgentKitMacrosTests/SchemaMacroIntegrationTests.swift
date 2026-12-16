import Foundation
import Testing
import SwiftAgentKit
import SwiftAgentKitMacros

@Schema
struct Book: Codable, Sendable, Equatable {
    let title: String
    let chapters: [String]
    let subtitle: String?
}

@Schema
enum BookStatus: String, Codable, Sendable {
    case draft
    case published = "live"
}

@Schema
struct Author: Codable, Sendable, Equatable {
    let name: String
}

@Schema
struct Library: Codable, Sendable, Equatable {
    let featured: Author
    let authors: [Author]
    let backup: Author?
    let status: BookStatus
    let founded: Date
    let homepage: URL
    let id: UUID
    let labels: [String?]
}

@Schema
struct Profile: Codable, Sendable, Equatable {
    let displayName: String
    let followerCount: Int

    enum CodingKeys: String, CodingKey {
        case displayName = "display_name"
        case followerCount = "follower_count"
    }
}

@Schema
enum AirportCode: String, Codable, Sendable {
    case sfo = "SFO"
    case jfk = "JFK"
}

@Schema
struct AirportQuery: Codable, Sendable, Equatable {
    let code: AirportCode
}

struct Airport: Codable, Sendable, Equatable {
    let city: String
}

@Schema
public struct PublicBook: Codable, Sendable {
    public let title: String
    public let subtitle: String?
}

/// A documented location.
@Schema
struct DocumentedPlace: Codable, Sendable {
    /// The city name.
    let city: String
    /// Optional notes about the place.
    let notes: String?
}

actor ToolProbe {
    private(set) var inputs: [AirportQuery] = []

    func record(_ input: AirportQuery) {
        inputs.append(input)
    }
}

@Suite("Schema macro integration")
struct SchemaMacroIntegrationTests {
    @Test func publicSchemaIsAccessible() {
        #expect(
            PublicBook.aiSchema == .object([
                "title": .required(.string()),
                "subtitle": .optional(.string()),
            ])
        )
    }

    @Test func derivedSchemasMatchHandwrittenSchemas() throws {
        #expect(
            Book.aiSchema == .object([
                "title": .required(.string()),
                "chapters": .required(.array(of: .string())),
                "subtitle": .optional(.string()),
            ])
        )
        #expect(BookStatus.aiSchema == .string(allowed: ["draft", "live"]))
        #expect(
            Profile.aiSchema == .object([
                "display_name": .required(.string()),
                "follower_count": .required(.integer()),
            ])
        )
        #expect(
            AirportQuery.aiSchema == .object([
                "code": .required(AirportCode.aiSchema),
            ])
        )
        #expect(AirportCode.aiSchema == .string(allowed: ["SFO", "JFK"]))
        #expect(
            Library.aiSchema == .object([
                "featured": .required(Author.aiSchema),
                "authors": .required(.array(of: Author.aiSchema)),
                "backup": .optional(Author.aiSchema),
                "status": .required(BookStatus.aiSchema),
                "founded": .required(.string(format: .dateTime)),
                "homepage": .required(.string()),
                "id": .required(.string()),
                "labels": .required(.array(of: .nullable(.string()))),
            ])
        )
        try Book.aiSchema.validateSchema()
        try BookStatus.aiSchema.validateSchema()
        try Library.aiSchema.validateSchema()
        try Profile.aiSchema.validateSchema()
        try AirportQuery.aiSchema.validateSchema()
    }

    @Test func validationHandlesRequiredOptionalNullableAndNestedFields() throws {
        let valid = JSONValue.object([
            "title": .string("Swift"),
            "chapters": .array([.string("Intro")]),
        ])
        #expect(try Book.aiSchema.validate(valid).isEmpty)

        let explicitNull = JSONValue.object([
            "title": .string("Swift"),
            "chapters": .array([.string("Intro")]),
            "subtitle": .null,
        ])
        #expect(try Book.aiSchema.validate(explicitNull).isEmpty)

        let missingRequired = JSONValue.object([
            "chapters": .array([.string("Intro")]),
        ])
        let missingIssues = try Book.aiSchema.validate(missingRequired)
        #expect(missingIssues == [ValidationIssue(pointer: "/title", code: .required)])

        let wrongTypes = JSONValue.object([
            "title": .string("Swift"),
            "chapters": .array([.number(1)]),
            "subtitle": .number(3),
            "extra": .bool(true),
        ])
        let wrongIssues = try Book.aiSchema.validate(wrongTypes)
        #expect(wrongIssues.contains(ValidationIssue(pointer: "/chapters/0", code: .typeMismatch(expected: "string", actual: "number"))))
        #expect(wrongIssues.contains(ValidationIssue(pointer: "/subtitle", code: .typeMismatch(expected: "string", actual: "number"))))
        #expect(wrongIssues.contains(ValidationIssue(pointer: "/extra", code: .additionalProperty)))

        let libraryValue = JSONValue.object([
            "featured": .object(["name": .string("Ada")]),
            "authors": .array([.object(["name": .string("Ada")])]),
            "backup": .null,
            "status": .string("live"),
            "founded": .string("2026-12-15T09:30:00Z"),
            "homepage": .string("https://example.com"),
            "id": .string("12345678-1234-1234-1234-123456789012"),
            "labels": .array([.string("swift"), .null]),
        ])
        #expect(try Library.aiSchema.validate(libraryValue).isEmpty)

        var invalidLibrary = libraryValue
        if case .object(var members) = invalidLibrary {
            members["status"] = .string("unknown")
            members["labels"] = .array([.number(1)])
            members["founded"] = .number(123)
            invalidLibrary = .object(members)
        }
        let libraryIssues = try Library.aiSchema.validate(invalidLibrary)
        #expect(libraryIssues.contains(ValidationIssue(pointer: "/status", code: .notAllowed)))
        #expect(libraryIssues.contains(ValidationIssue(pointer: "/labels/0", code: .typeMismatch(expected: "string", actual: "number"))))
        #expect(libraryIssues.contains(ValidationIssue(pointer: "/founded", code: .typeMismatch(expected: "string", actual: "number"))))
    }

    @Test func outputObjectDecodesGeneratedSchemaIncludingDatesAndNestedTypes() throws {
        let uuid = try #require(UUID(uuidString: "12345678-1234-1234-1234-123456789012"))
        let homepage = try #require(URL(string: "https://example.com"))
        let payload = JSONValue.object([
            "featured": .object(["name": .string("Ada")]),
            "authors": .array([
                .object(["name": .string("Ada")]),
                .object(["name": .string("Grace")]),
            ]),
            "backup": .null,
            "status": .string("live"),
            "founded": .string("2023-11-14T22:13:20Z"),
            "homepage": .string("https://example.com"),
            "id": .string(uuid.uuidString),
            "labels": .array([.string("swift"), .null]),
        ])
        let output = Output.object(Library.self, name: "library", schema: Library.aiSchema)
        let library = try output.decode(text: payload.encodedString(), finishReason: .stop)
        #expect(library.featured == Author(name: "Ada"))
        #expect(library.authors == [Author(name: "Ada"), Author(name: "Grace")])
        #expect(library.backup == nil)
        #expect(library.status == .published)
        #expect(library.founded == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(library.homepage == homepage)
        #expect(library.id == uuid)
        #expect(library.labels == ["swift", nil])
    }

    @Test func outputObjectDecodesSnakeCaseCodingKeys() throws {
        let payload = JSONValue.object([
            "display_name": .string("Ada Lovelace"),
            "follower_count": .number(42),
        ])
        let output = Output.object(Profile.self, name: "profile", schema: Profile.aiSchema)
        let profile = try output.decode(text: payload.encodedString(), finishReason: .stop)
        #expect(profile == Profile(displayName: "Ada Lovelace", followerCount: 42))
    }

    @Test func outputRejectsSchemaViolationsWithPointer() throws {
        let output = Output.object(Book.self, name: "book", schema: Book.aiSchema)
        do {
            _ = try output.decode(text: #"{"title":"Swift"}"#, finishReason: .stop)
            Issue.record("Expected missing required chapter field to fail validation.")
        } catch let error as AIError {
            #expect(error.kind == .schema)
            #expect(error.path == "/chapters")
            #expect(error.issues.contains(ValidationIssue(pointer: "/chapters", code: .required)))
        }
    }

    @Test func generateTextUsesSchemaDerivedFromMacro() async throws {
        let json = #"{"title":"Swift Concurrency","chapters":["Tasks","Actors"],"subtitle":null}"#
        let model = MockLanguageModel(replies: [
            .step(ModelStep(text: json, finishReason: .stop))
        ])
        let output = Output.object(Book.self, name: "book", schema: Book.aiSchema)
        let result = try await generateText(
            model: model,
            prompt: "Make a book.",
            output: output
        )
        #expect(result.output == Book(title: "Swift Concurrency", chapters: ["Tasks", "Actors"], subtitle: nil))
        #expect(result.finishReason == .stop)
        let request = try #require(model.recordedRequests.first)
        #expect(request.output == .structured(name: "book", schema: Book.aiSchema))
    }

    @Test func toolUsesSchemaDerivedFromMacroAndValidatesBeforeClosure() async throws {
        let probe = ToolProbe()
        let lookup = tool(
            "lookup_airport",
            description: "Look up the city for an airport code.",
            input: AirportQuery.self,
            schema: AirportQuery.aiSchema
        ) { input, _ in
            await probe.record(input)
            return Airport(city: input.code == .sfo ? "San Francisco" : "New York")
        }

        let model = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(
                        callID: "call_1",
                        name: "lookup_airport",
                        arguments: .object(["code": .string("SFO")])
                    )),
                ],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "SFO serves San Francisco.", finishReason: .stop)),
        ])
        let agent = try ToolLoopAgent(model: model, tools: [lookup], stopWhen: .stepCount(4))
        let reply = try await agent.generate(prompt: "Which city does SFO serve?")
        #expect(reply.text == "SFO serves San Francisco.")
        let toolResult = try #require(reply.steps.first?.toolResults.first)
        #expect(toolResult.outcome == .success(.object(["city": .string("San Francisco")])))
        #expect(await probe.inputs == [AirportQuery(code: .sfo)])
        let request = try #require(model.recordedRequests.first)
        #expect(request.tools.map(\.schema) == [AirportQuery.aiSchema])

        let rejectedProbe = ToolProbe()
        let rejectingLookup = tool(
            "lookup_airport",
            description: "Look up the city for an airport code.",
            input: AirportQuery.self,
            schema: AirportQuery.aiSchema
        ) { input, _ in
            await rejectedProbe.record(input)
            return Airport(city: "unreachable")
        }
        let rejectingModel = MockLanguageModel(replies: [
            .step(ModelStep(
                parts: [
                    .toolCall(ToolCall(
                        callID: "call_bad",
                        name: "lookup_airport",
                        arguments: .object(["code": .string("LAX")])
                    )),
                ],
                finishReason: .toolCalls
            )),
            .step(ModelStep(text: "LAX is not supported.", finishReason: .stop)),
        ])
        let rejectingAgent = try ToolLoopAgent(model: rejectingModel, tools: [rejectingLookup], stopWhen: .stepCount(4))
        let rejectedReply = try await rejectingAgent.generate(prompt: "Which city does LAX serve?")
        #expect(rejectedReply.text == "LAX is not supported.")
        let rejectedResult = try #require(rejectedReply.steps.first?.toolResults.first)
        #expect(rejectedResult.failure?.code == .invalidInput)
        #expect(await rejectedProbe.inputs.isEmpty)
    }

    @Test func docCommentsBecomeSchemaDescriptions() throws {
        #expect(DocumentedPlace.aiSchema.schemaDescription == "A documented location.")
        #expect(DocumentedPlace.aiSchema.underlyingSchema == .object([
            "city": .required(.string().describe("The city name.")),
            "notes": .optional(.string().describe("Optional notes about the place.")),
        ]))
        let json = DocumentedPlace.aiSchema.jsonSchema
        #expect(json["description"] == .string("A documented location."))
        #expect(json["properties"]?["city"]?["description"] == .string("The city name."))
        #expect(json["properties"]?["notes"]?["description"] == .string("Optional notes about the place."))
        let output = Output.object(DocumentedPlace.self, name: "place", schema: DocumentedPlace.aiSchema)
        let value = try output.decode(
            text: #"{"city":"Paris","notes":null}"#,
            finishReason: .stop
        )
        #expect(value.city == "Paris")
        #expect(value.notes == nil)
    }

    @Test func numericDatesAreRejectedByTheGeneratedSchema() throws {
        let output = Output.object(Library.self, name: "library", schema: Library.aiSchema)
        do {
            _ = try output.decode(
                text: #"{"featured":{"name":"Ada"},"authors":[],"backup":null,"status":"live","founded":123456789,"homepage":"https://example.com","id":"12345678-1234-1234-1234-123456789012","labels":[]}"#,
                finishReason: .stop
            )
            Issue.record("Expected numeric dates to fail schema validation.")
        } catch let error as AIError {
            #expect(error.kind == .schema)
            #expect(error.path == "/founded")
            #expect(error.issues.contains(ValidationIssue(pointer: "/founded", code: .typeMismatch(expected: "string", actual: "number"))))
        }
    }
}
