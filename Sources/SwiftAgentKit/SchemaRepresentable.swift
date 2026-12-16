/// A type that describes its own structured-output ``Schema``.
///
/// Conform a `Codable` struct or a `String`-backed enum to this protocol by hand, or
/// attach the `@Schema` macro from `SwiftAgentKitMacros` to generate ``aiSchema``:
///
/// ```swift
/// @Schema
/// struct Book: Codable, Sendable {
///     let title: String
///     let chapters: [String]
/// }
/// ```
///
/// The derived schema feeds the same local validator and provider lowering as a
/// handwritten ``Schema``.
public protocol AISchemaRepresentable: Sendable {
    /// The schema describing values of this type.
    static var aiSchema: Schema { get }
}