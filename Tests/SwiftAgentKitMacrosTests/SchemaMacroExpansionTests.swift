import Testing
import SwiftAgentKitMacros
import SwiftAgentKitMacrosPlugin
import SwiftSyntaxMacrosTestSupport

private func assertSchemaExpansion(
    _ source: String,
    expandedSource: String,
    diagnostics: [DiagnosticSpec] = []
) {
    assertMacroExpansion(
        source,
        expandedSource: expandedSource,
        diagnostics: diagnostics,
        macros: ["Schema": SchemaMacro.self]
    )
}

@Suite("Schema macro expansion")
struct SchemaMacroExpansionTests {
    @Test func structWithPrimitivesAndOptional() {
        assertSchemaExpansion(
            """
            @Schema
            struct Book: Codable, Sendable {
                let title: String
                let chapters: [String]
                let subtitle: String?
            }
            """,
            expandedSource: """
            struct Book: Codable, Sendable {
                let title: String
                let chapters: [String]
                let subtitle: String?
            }

            extension Book: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "title": .required(.string()),
                        "chapters": .required(.array(of: .string())),
                        "subtitle": .optional(.string()),
                    ])
                }
            }
            """
        )
    }

    @Test func structWithAllSupportedPrimitiveTypes() {
        assertSchemaExpansion(
            """
            @Schema
            struct Sample: Codable, Sendable {
                let text: String
                let flag: Bool
                let count: Int
                let small: Int8
                let large: UInt64
                let ratio: Double
                let approximate: Float
                let date: Date
                let link: URL
                let id: UUID
            }
            """,
            expandedSource: """
            struct Sample: Codable, Sendable {
                let text: String
                let flag: Bool
                let count: Int
                let small: Int8
                let large: UInt64
                let ratio: Double
                let approximate: Float
                let date: Date
                let link: URL
                let id: UUID
            }

            extension Sample: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "text": .required(.string()),
                        "flag": .required(.boolean),
                        "count": .required(.integer()),
                        "small": .required(.integer()),
                        "large": .required(.integer()),
                        "ratio": .required(.number()),
                        "approximate": .required(.number()),
                        "date": .required(.string(format: .dateTime)),
                        "link": .required(.string()),
                        "id": .required(.string()),
                    ])
                }
            }
            """
        )
    }

    @Test func nestedTypesArraysAndOptionals() {
        assertSchemaExpansion(
            """
            @Schema
            struct Catalog: Codable, Sendable {
                let featured: Book
                let backup: Book?
                let books: [Book]
                let optionalBooks: [Book]?
                let titles: [String?]
                let grid: [[Int]]
                let legacy: Array<String>
                let maybe: Optional<Bool>
            }
            """,
            expandedSource: """
            struct Catalog: Codable, Sendable {
                let featured: Book
                let backup: Book?
                let books: [Book]
                let optionalBooks: [Book]?
                let titles: [String?]
                let grid: [[Int]]
                let legacy: Array<String>
                let maybe: Optional<Bool>
            }

            extension Catalog: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "featured": .required(Book.aiSchema),
                        "backup": .optional(Book.aiSchema),
                        "books": .required(.array(of: Book.aiSchema)),
                        "optionalBooks": .optional(.array(of: Book.aiSchema)),
                        "titles": .required(.array(of: .nullable(.string()))),
                        "grid": .required(.array(of: .array(of: .integer()))),
                        "legacy": .required(.array(of: .string())),
                        "maybe": .optional(.boolean),
                    ])
                }
            }
            """
        )
    }

    @Test func qualifiedTypes() {
        assertSchemaExpansion(
            """
            @Schema
            struct Qualified: Codable, Sendable {
                let date: Foundation.Date
                let text: Swift.String
                let author: SomeModule.Author
            }
            """,
            expandedSource: """
            struct Qualified: Codable, Sendable {
                let date: Foundation.Date
                let text: Swift.String
                let author: SomeModule.Author
            }

            extension Qualified: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "date": .required(.string(format: .dateTime)),
                        "text": .required(.string()),
                        "author": .required(SomeModule.Author.aiSchema),
                    ])
                }
            }
            """
        )
    }

    @Test func publicAndPackageAccess() {
        assertSchemaExpansion(
            """
            @Schema
            public struct PublicBook: Codable, Sendable {
                public let title: String
            }
            """,
            expandedSource: """
            public struct PublicBook: Codable, Sendable {
                public let title: String
            }

            extension PublicBook: AISchemaRepresentable {
                public static var aiSchema: Schema {
                    .object([
                        "title": .required(.string()),
                    ])
                }
            }
            """
        )
        assertSchemaExpansion(
            """
            @Schema
            package struct PackageBook: Codable, Sendable {
                package let title: String
            }
            """,
            expandedSource: """
            package struct PackageBook: Codable, Sendable {
                package let title: String
            }

            extension PackageBook: AISchemaRepresentable {
                package static var aiSchema: Schema {
                    .object([
                        "title": .required(.string()),
                    ])
                }
            }
            """
        )
    }

    @Test func literalCodingKeysRenameAndOmitProperties() {
        assertSchemaExpansion(
            """
            @Schema
            struct User: Codable, Sendable {
                let displayName: String
                let age: Int
                let nickname: String?
                let secret: String

                enum CodingKeys: String, CodingKey {
                    case displayName = "display_name"
                    case age
                    case nickname = "nick"
                }
            }
            """,
            expandedSource: """
            struct User: Codable, Sendable {
                let displayName: String
                let age: Int
                let nickname: String?
                let secret: String

                enum CodingKeys: String, CodingKey {
                    case displayName = "display_name"
                    case age
                    case nickname = "nick"
                }
            }

            extension User: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "display_name": .required(.string()),
                        "age": .required(.integer()),
                        "nick": .optional(.string()),
                    ])
                }
            }
            """
        )
    }

    @Test func computedStaticAndObservedProperties() {
        assertSchemaExpansion(
            """
            @Schema
            struct Mixed: Codable, Sendable {
                let title: String
                var count: Int = 3
                var total: Int { count * 2 }
                static let shared = "x"
                lazy var cached: String = "initial"
                var observed: String {
                    willSet { print(newValue) }
                    didSet { print(observed) }
                }
            }
            """,
            expandedSource: """
            struct Mixed: Codable, Sendable {
                let title: String
                var count: Int = 3
                var total: Int { count * 2 }
                static let shared = "x"
                lazy var cached: String = "initial"
                var observed: String {
                    willSet { print(newValue) }
                    didSet { print(observed) }
                }
            }

            extension Mixed: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "title": .required(.string()),
                        "count": .required(.integer()),
                        "cached": .required(.string()),
                        "observed": .required(.string()),
                    ])
                }
            }
            """
        )
    }

    @Test func emptyStruct() {
        assertSchemaExpansion(
            """
            @Schema
            struct Empty: Codable, Sendable {}
            """,
            expandedSource: """
            struct Empty: Codable, Sendable {}

            extension Empty: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([:])
                }
            }
            """
        )
    }

    @Test func enumCasesAndRawValues() {
        assertSchemaExpansion(
            """
            @Schema
            enum Status: String, Codable, Sendable {
                case draft
                case published = "live"
                case hidden, visible
            }
            """,
            expandedSource: """
            enum Status: String, Codable, Sendable {
                case draft
                case published = "live"
                case hidden, visible
            }

            extension Status: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .string(allowed: ["draft", "live", "hidden", "visible"])
                }
            }
            """
        )
    }

    @Test func publicEnumWithEscapedRawValue() {
        assertSchemaExpansion(
            """
            @Schema
            public enum Escape: String, Codable, Sendable {
                case newline = "line\\nbreak"
            }
            """,
            expandedSource: """
            public enum Escape: String, Codable, Sendable {
                case newline = "line\\nbreak"
            }

            extension Escape: AISchemaRepresentable {
                public static var aiSchema: Schema {
                    .string(allowed: ["line\\nbreak"])
                }
            }
            """
        )
    }

    @Test func docCommentsBecomeSchemaDescriptionsAndDefaultsDoNotChangeRequiredness() {
        assertSchemaExpansion(
            """
            /// A documented page.
            ///
            /// Used in lists.
            @Schema
            struct Documented: Codable, Sendable {
                /// The display title.
                ///
                /// Kept short for lists.
                let title: String
                /// Number of pages.
                let pages: Int = 100
                /// An optional summary.
                let summary: String?
            }
            """,
            expandedSource: """
            /// A documented page.
            ///
            /// Used in lists.
            struct Documented: Codable, Sendable {
                /// The display title.
                ///
                /// Kept short for lists.
                let title: String
                /// Number of pages.
                let pages: Int = 100
                /// An optional summary.
                let summary: String?
            }

            extension Documented: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .object([
                        "title": .required(.string().describe("The display title.\\n\\nKept short for lists.")),
                        "pages": .required(.integer().describe("Number of pages.")),
                        "summary": .optional(.string().describe("An optional summary.")),
                    ]).describe("A documented page.\\n\\nUsed in lists.")
                }
            }
            """
        )
    }

    @Test func blockDocCommentsAndEnumDescriptionsAreRead() {
        assertSchemaExpansion(
            """
            /**
             A status value.
             */
            @Schema
            enum Status: String, Codable, Sendable {
                case active
                /** The paused state. */
                case paused
            }
            """,
            expandedSource: """
            /**
             A status value.
             */
            enum Status: String, Codable, Sendable {
                case active
                /** The paused state. */
                case paused
            }

            extension Status: AISchemaRepresentable {
                static var aiSchema: Schema {
                    .string(allowed: ["active", "paused"]).describe("A status value.")
                }
            }
            """
        )
    }
}