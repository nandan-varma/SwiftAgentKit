@_exported import SwiftAgentKit

/// Derives a ``Schema`` from a `Codable` struct or a `String`-backed enum.
///
/// Attach `@Schema` to a concrete `Codable` struct with synthesized `Codable`
/// conformance, or to an enum whose raw value type is `String` and whose cases have
/// no associated values. The macro adds conformance to `AISchemaRepresentable` and
/// generates `aiSchema` using the same `Schema` value as a handwritten declaration:
///
/// ```swift
/// @Schema
/// struct Book: Codable, Sendable {
///     let title: String
///     let chapters: [String]
///     let subtitle: String?
/// }
///
/// let output = Output.object(Book.self, name: "book", schema: Book.aiSchema)
/// ```
///
/// ## Supported field types
///
/// - `String`, `URL` and `UUID` map to `Schema/string(allowed:minLength:maxLength:)`.
/// - `Bool` maps to `Schema/boolean`.
/// - `Int`, `Int8`, `Int16`, `Int32`, `Int64`, `UInt`, `UInt8`, `UInt16`,
///   `UInt32` and `UInt64` map to `Schema/integer(minimum:maximum:)`.
/// - `Double`, `Float`, `Float32`, `Float64` and `CGFloat` map to
///   `Schema/number(minimum:maximum:)`.
/// - `Date` maps to `Schema/string(allowed:minLength:maxLength:format:)` with
///   `SchemaFormat/dateTime` (`"format": "date-time"`). Decode dates from ISO-8601
///   strings with `JSONDecoder.DateDecodingStrategy/iso8601`, which SwiftAgentKit's
///   output and tool decoding use.
/// - Arrays map to `Schema/array(of:minItems:maxItems:)`.
/// - Optionals make the enclosing object property optional
///   (`SchemaProperty/optional(_:)`) and array elements nullable
///   (`Schema/nullable(_:)`). A property's default value never changes its
///   requiredness; only the declared optional type does.
/// - Any other concrete named type is emitted as `Type.aiSchema`, so nested
///   `@Schema` types compose without duplicating declarations.
///
/// Declare `enum CodingKeys: String, CodingKey` with literal string raw values to
/// change wire keys. Stored properties omitted from `CodingKeys` are omitted from
/// the schema just as they are from synthesized `Codable` encoding.
///
/// Doc comments on the type and stored properties become schema descriptions via
/// `Schema/describe(_:)`. Line (`///`) and block (`/** ... */`) doc comments are read.
///
/// Generics, direct recursion, custom `Codable` implementations, dictionaries,
/// sets, tuples, functions, existentials and implicitly unwrapped optionals are
/// rejected with a compiler diagnostic at the offending declaration.
@attached(extension, conformances: AISchemaRepresentable, names: named(aiSchema))
public macro Schema() = #externalMacro(module: "SwiftAgentKitMacrosPlugin", type: "SchemaMacro")