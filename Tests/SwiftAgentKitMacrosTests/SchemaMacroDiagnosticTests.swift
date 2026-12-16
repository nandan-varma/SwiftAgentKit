import Testing
import SwiftAgentKitMacros
import SwiftAgentKitMacrosPlugin
import SwiftSyntaxMacrosTestSupport

private func assertSchemaDiagnostic(
    _ source: String,
    expandedSource: String,
    message: String,
    line: Int,
    column: Int
) {
    assertMacroExpansion(
        source,
        expandedSource: expandedSource,
        diagnostics: [.init(message: message, line: line, column: column)],
        macros: ["Schema": SchemaMacro.self]
    )
}

@Suite("Schema macro diagnostics")
struct SchemaMacroDiagnosticTests {
    @Test func rejectsClass() {
        assertSchemaDiagnostic(
            """
            @Schema
            final class Legacy {}
            """,
            expandedSource: """
            final class Legacy {}
            """,
            message: "@Schema can only be attached to a struct or a String-backed enum.",
            line: 1,
            column: 1
        )
    }

    @Test func rejectsSchemaMacroArguments() {
        assertSchemaDiagnostic(
            """
            @Schema(description: "x")
            struct Bad: Codable {
                let value: String
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
            }
            """,
            message: "The @Schema macro does not accept arguments.",
            line: 1,
            column: 9
        )
    }

    @Test func rejectsGenericStruct() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Box<T>: Codable {
                let value: T
            }
            """,
            expandedSource: """
            struct Box<T>: Codable {
                let value: T
            }
            """,
            message: "Generic types are not supported by @Schema; use a concrete type or declare the schema manually.",
            line: 2,
            column: 11
        )
    }

    @Test func rejectsGenericEnum() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Boxed<T>: String, Codable {
                case a
            }
            """,
            expandedSource: """
            enum Boxed<T>: String, Codable {
                case a
            }
            """,
            message: "Generic types are not supported by @Schema; use a concrete type or declare the schema manually.",
            line: 2,
            column: 11
        )
    }

    @Test func rejectsDictionarySugarField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let map: [String: Int]
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let map: [String: Int]
            }
            """,
            message: "Dictionary types are not supported by @Schema; use an array of key/value structs or declare the schema manually.",
            line: 3,
            column: 14
        )
    }

    @Test func rejectsDictionaryGenericField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let map: Dictionary<String, Int>
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let map: Dictionary<String, Int>
            }
            """,
            message: "Collection type 'Dictionary' is not supported by @Schema; only Array fields are supported.",
            line: 3,
            column: 14
        )
    }

    @Test func rejectsSetField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let tags: Set<String>
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let tags: Set<String>
            }
            """,
            message: "Collection type 'Set' is not supported by @Schema; only Array fields are supported.",
            line: 3,
            column: 15
        )
    }

    @Test func rejectsTupleField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let pair: (Int, String)
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let pair: (Int, String)
            }
            """,
            message: "Tuple types are not supported by @Schema; use a struct with named properties or declare the schema manually.",
            line: 3,
            column: 15
        )
    }

    @Test func rejectsFunctionField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let action: () -> Void
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let action: () -> Void
            }
            """,
            message: "Function types are not supported by @Schema.",
            line: 3,
            column: 17
        )
    }

    @Test func rejectsExistentialField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: any Codable
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: any Codable
            }
            """,
            message: "Existential or opaque types are not supported by @Schema; use a concrete type.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsImplicitlyUnwrappedOptionalField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String!
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String!
            }
            """,
            message: "Implicitly unwrapped optional types are not supported by @Schema; use a regular optional.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsNestedOptionalField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String??
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String??
            }
            """,
            message: "Nested optional types are not supported by @Schema; use a single optional type.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsVoidField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: Void
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: Void
            }
            """,
            message: "Void fields are not supported by @Schema.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsAnyField() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: Any
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: Any
            }
            """,
            message: "Type 'Any' is not supported by @Schema; use a concrete type.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsDirectRecursion() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Node: Codable {
                let next: Node?
            }
            """,
            expandedSource: """
            struct Node: Codable {
                let next: Node?
            }
            """,
            message: "Recursive type 'Node' is not supported by @Schema; break the cycle with a non-recursive DTO or declare the schema manually.",
            line: 3,
            column: 15
        )
    }

    @Test func rejectsRecursionInsideArray() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Tree: Codable {
                let children: [Tree]
            }
            """,
            expandedSource: """
            struct Tree: Codable {
                let children: [Tree]
            }
            """,
            message: "Recursive type 'Tree' is not supported by @Schema; break the cycle with a non-recursive DTO or declare the schema manually.",
            line: 3,
            column: 20
        )
    }

    @Test func rejectsGenericFieldType() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let boxed: Box<Int>
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let boxed: Box<Int>
            }
            """,
            message: "Generic type 'Box<Int>' is not supported by @Schema; use a concrete type, Array or Optional.",
            line: 3,
            column: 16
        )
    }

    @Test func rejectsPropertyWrapperAttribute() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                @Wrapper var value: String
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                @Wrapper var value: String
            }
            """,
            message: "Attributes on stored property 'value' are not supported by @Schema, including property wrappers.",
            line: 3,
            column: 5
        )
    }

    @Test func rejectsMissingTypeAnnotation() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value = 1
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value = 1
            }
            """,
            message: "Stored property 'value' must declare an explicit type for @Schema.",
            line: 3,
            column: 9
        )
    }

    @Test func rejectsTuplePropertyPattern() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let (first, second): (Int, Int)
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let (first, second): (Int, Int)
            }
            """,
            message: "Stored properties must use a simple identifier name for @Schema.",
            line: 3,
            column: 9
        )
    }

    @Test func rejectsCustomDecoder() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                init(from decoder: Decoder) throws {}
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                init(from decoder: Decoder) throws {}
            }
            """,
            message: "Custom Codable decoding is not supported by @Schema; remove 'init(from:)' and let Swift synthesize Codable, or declare the schema manually.",
            line: 3,
            column: 5
        )
    }

    @Test func rejectsCustomEncoder() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                func encode(to encoder: Encoder) throws {}
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                func encode(to encoder: Encoder) throws {}
            }
            """,
            message: "Custom Codable encoding is not supported by @Schema; remove 'encode(to:)' and let Swift synthesize Codable, or declare the schema manually.",
            line: 3,
            column: 5
        )
    }

    @Test func rejectsNonStringCodingKeys() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String
                enum CodingKeys: CodingKey {
                    case value
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
                enum CodingKeys: CodingKey {
                    case value
                }
            }
            """,
            message: "CodingKeys must be declared as 'enum CodingKeys: String, CodingKey' for @Schema.",
            line: 4,
            column: 5
        )
    }

    @Test func rejectsCodingKeysAssociatedValue() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value(String)
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value(String)
                }
            }
            """,
            message: "CodingKeys cases must not have associated values.",
            line: 5,
            column: 14
        )
    }

    @Test func rejectsCodingKeysInterpolation() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value = "val\\(suffix)"
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value = "val\\(suffix)"
                }
            }
            """,
            message: "CodingKeys raw value must not contain string interpolation.",
            line: 5,
            column: 22
        )
    }

    @Test func rejectsCodingKeysDuplicateRawValue() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let first: String
                let second: String
                enum CodingKeys: String, CodingKey {
                    case first = "same"
                    case second = "same"
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let first: String
                let second: String
                enum CodingKeys: String, CodingKey {
                    case first = "same"
                    case second = "same"
                }
            }
            """,
            message: "Duplicate CodingKeys raw value 'same' is not supported by @Schema.",
            line: 7,
            column: 14
        )
    }

    @Test func rejectsCodingKeysUnknownProperty() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case missing
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case missing
                }
            }
            """,
            message: "CodingKeys case 'missing' does not match any stored property.",
            line: 5,
            column: 14
        )
    }

    @Test func rejectsCustomCodingKeysMember() {
        assertSchemaDiagnostic(
            """
            @Schema
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value
                    var custom: String { "x" }
                }
            }
            """,
            expandedSource: """
            struct Bad: Codable {
                let value: String
                enum CodingKeys: String, CodingKey {
                    case value
                    var custom: String { "x" }
                }
            }
            """,
            message: "Custom CodingKeys implementations are not supported by @Schema; use literal string cases only.",
            line: 6,
            column: 9
        )
    }

    @Test func rejectsCustomEnumDecoder() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Bad: String, Codable {
                case a
                init(from decoder: Decoder) throws { fatalError() }
            }
            """,
            expandedSource: """
            enum Bad: String, Codable {
                case a
                init(from decoder: Decoder) throws { fatalError() }
            }
            """,
            message: "Custom Codable decoding is not supported by @Schema; remove 'init(from:)' and let Swift synthesize Codable, or declare the schema manually.",
            line: 4,
            column: 5
        )
    }

    @Test func rejectsCustomEnumEncoder() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Bad: String, Codable {
                case a
                func encode(to encoder: Encoder) throws { fatalError() }
            }
            """,
            expandedSource: """
            enum Bad: String, Codable {
                case a
                func encode(to encoder: Encoder) throws { fatalError() }
            }
            """,
            message: "Custom Codable encoding is not supported by @Schema; remove 'encode(to:)' and let Swift synthesize Codable, or declare the schema manually.",
            line: 4,
            column: 5
        )
    }

    @Test func rejectsNonLiteralEnumRawValue() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Alias: String, Codable {
                case value = someConstant
            }
            """,
            expandedSource: """
            enum Alias: String, Codable {
                case value = someConstant
            }
            """,
            message: "Enum case 'value' raw value must be a literal string, not 'someConstant'.",
            line: 3,
            column: 18
        )
    }

    @Test func rejectsInterpolatedEnumRawValue() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Greeting: String, Codable {
                case hello = "hi \\(name)"
            }
            """,
            expandedSource: """
            enum Greeting: String, Codable {
                case hello = "hi \\(name)"
            }
            """,
            message: "Enum case 'hello' raw value must not contain string interpolation.",
            line: 3,
            column: 18
        )
    }

    @Test func rejectsAssociatedValuesInEnum() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Payload: String, Codable {
                case text(String)
            }
            """,
            expandedSource: """
            enum Payload: String, Codable {
                case text(String)
            }
            """,
            message: "Enum case 'text' has associated values, which @Schema does not support; use a String-backed enum or a struct.",
            line: 3,
            column: 10
        )
    }

    @Test func rejectsEnumWithoutStringRawType() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Priority: Int, Codable {
                case low
            }
            """,
            expandedSource: """
            enum Priority: Int, Codable {
                case low
            }
            """,
            message: "@Schema supports only String-backed enums; add ': String' as the enum's raw type.",
            line: 2,
            column: 6
        )
    }

    @Test func rejectsEnumWithoutRawType() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Direction: Codable {
                case north
            }
            """,
            expandedSource: """
            enum Direction: Codable {
                case north
            }
            """,
            message: "@Schema supports only String-backed enums; add ': String' as the enum's raw type.",
            line: 2,
            column: 6
        )
    }

    @Test func rejectsEmptyEnum() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Empty: String, Codable {}
            """,
            expandedSource: """
            enum Empty: String, Codable {}
            """,
            message: "Enum 'Empty' must declare at least one case to derive a Schema.",
            line: 2,
            column: 6
        )
    }

    @Test func rejectsDuplicateEnumRawValue() {
        assertSchemaDiagnostic(
            """
            @Schema
            enum Duplicate: String, Codable {
                case first = "same"
                case second = "same"
            }
            """,
            expandedSource: """
            enum Duplicate: String, Codable {
                case first = "same"
                case second = "same"
            }
            """,
            message: "Duplicate enum raw value 'same' is not supported by @Schema.",
            line: 4,
            column: 10
        )
    }
}