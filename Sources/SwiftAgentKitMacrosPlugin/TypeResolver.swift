import SwiftSyntax

/// The schema shape derived from a Swift field type.
indirect enum ResolvedSchemaType {
    /// A primitive schema expression such as `.string()`.
    case primitive(String)
    /// A reference to another schema-providing type, rendered as `Type.aiSchema`.
    case reference(String)
    /// An array of the element type.
    case array(ResolvedSchemaType)
    /// An optional type.
    case optional(ResolvedSchemaType)

    /// The schema expression for a value position. Optionals lower to `.nullable`.
    func renderedSchema() -> String {
        switch self {
        case .primitive(let expression):
            return expression
        case .reference(let name):
            return "\(name).aiSchema"
        case .array(let element):
            return ".array(of: \(element.renderedSchema()))"
        case .optional(let inner):
            return ".nullable(\(inner.renderedSchema()))"
        }
    }
}

/// Resolves Swift field type syntax into primitive, array, optional or referenced schemas.
struct SchemaTypeResolver {
    /// The name of the type the macro is attached to, used to reject direct recursion.
    let declaringTypeName: String

    func resolve(_ type: TypeSyntax) throws -> ResolvedSchemaType {
        if let optional = type.as(OptionalTypeSyntax.self) {
            let inner = try resolve(optional.wrappedType)
            return try wrapOptional(inner, at: type)
        }
        if type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Implicitly unwrapped optional types are not supported by @Schema; use a regular optional."
            )
        }
        if let array = type.as(ArrayTypeSyntax.self) {
            return .array(try resolve(array.element))
        }
        if type.is(DictionaryTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Dictionary types are not supported by @Schema; use an array of key/value structs or declare the schema manually."
            )
        }
        if type.is(TupleTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Tuple types are not supported by @Schema; use a struct with named properties or declare the schema manually."
            )
        }
        if type.is(FunctionTypeSyntax.self) {
            throw SchemaMacroError(type, "Function types are not supported by @Schema.")
        }
        if type.is(AttributedTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Attributed types are not supported by @Schema; use an unannotated concrete field type."
            )
        }
        if type.is(SomeOrAnyTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Existential or opaque types are not supported by @Schema; use a concrete type."
            )
        }
        if type.is(MetatypeTypeSyntax.self) {
            throw SchemaMacroError(type, "Metatype fields are not supported by @Schema.")
        }
        if type.is(CompositionTypeSyntax.self) {
            throw SchemaMacroError(
                type,
                "Protocol composition types are not supported by @Schema; use a concrete type."
            )
        }
        if let identifier = type.as(IdentifierTypeSyntax.self) {
            return try resolveIdentifier(identifier)
        }
        if let member = type.as(MemberTypeSyntax.self) {
            return try resolveMember(member)
        }
        throw SchemaMacroError(
            type,
            "Field type '\(type.trimmedDescription)' is not supported by @Schema; use a primitive, an array, an optional, or a type that conforms to AISchemaRepresentable."
        )
    }

    private func wrapOptional(_ inner: ResolvedSchemaType, at type: TypeSyntax) throws -> ResolvedSchemaType {
        if case .optional = inner {
            throw SchemaMacroError(
                type,
                "Nested optional types are not supported by @Schema; use a single optional type."
            )
        }
        return .optional(inner)
    }

    private func resolveIdentifier(_ identifier: IdentifierTypeSyntax) throws -> ResolvedSchemaType {
        let name = identifier.name.text
        if let genericClause = identifier.genericArgumentClause {
            if name == "Dictionary" || name == "Set" {
                throw SchemaMacroError(
                    identifier,
                    "Collection type '\(name)' is not supported by @Schema; only Array fields are supported."
                )
            }
            let arguments = genericClause.arguments
            guard arguments.count == 1, case .type(let argument) = arguments.first?.argument else {
                throw SchemaMacroError(
                    identifier,
                    "Generic type '\(identifier.trimmedDescription)' is not supported by @Schema; use a concrete type, Array or Optional."
                )
            }
            switch name {
            case "Optional":
                let inner = try resolve(argument)
                return try wrapOptional(inner, at: TypeSyntax(identifier))
            case "Array":
                return .array(try resolve(argument))
            default:
                throw SchemaMacroError(
                    identifier,
                    "Generic type '\(identifier.trimmedDescription)' is not supported by @Schema; use a concrete type, Array or Optional."
                )
            }
        }
        if let primitive = primitiveExpression(for: name) {
            return .primitive(primitive)
        }
        switch name {
        case "Dictionary", "Set":
            throw SchemaMacroError(
                identifier,
                "Collection type '\(name)' is not supported by @Schema; only Array fields are supported."
            )
        case "Void":
            throw SchemaMacroError(identifier, "Void fields are not supported by @Schema.")
        case "Any", "AnyObject", "AnyHashable":
            throw SchemaMacroError(
                identifier,
                "Type '\(name)' is not supported by @Schema; use a concrete type."
            )
        case declaringTypeName, "Self":
            throw SchemaMacroError(
                identifier,
                "Recursive type '\(declaringTypeName)' is not supported by @Schema; break the cycle with a non-recursive DTO or declare the schema manually."
            )
        default:
            return .reference(name)
        }
    }

    private func resolveMember(_ member: MemberTypeSyntax) throws -> ResolvedSchemaType {
        if member.genericArgumentClause != nil {
            throw SchemaMacroError(
                member,
                "Generic type '\(member.trimmedDescription)' is not supported by @Schema; use a concrete type, Array or Optional."
            )
        }
        if let base = member.baseType.as(IdentifierTypeSyntax.self), base.genericArgumentClause == nil {
            let qualifier = base.name.text
            if qualifier == "Swift" || qualifier == "Foundation" {
                if let primitive = primitiveExpression(for: member.name.text) {
                    return .primitive(primitive)
                }
            }
        }
        let fullName = member.trimmedDescription
        if member.name.text == declaringTypeName {
            throw SchemaMacroError(
                member,
                "Recursive type '\(declaringTypeName)' is not supported by @Schema; break the cycle with a non-recursive DTO or declare the schema manually."
            )
        }
        return .reference(fullName)
    }

    private func primitiveExpression(for name: String) -> String? {
        switch name {
        case "String", "URL", "UUID":
            return ".string()"
        case "Bool":
            return ".boolean"
        case "Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64":
            return ".integer()"
        case "Double", "Float", "Float32", "Float64", "CGFloat":
            return ".number()"
        case "Date":
            return ".string(format: .dateTime)"
        default:
            return nil
        }
    }
}