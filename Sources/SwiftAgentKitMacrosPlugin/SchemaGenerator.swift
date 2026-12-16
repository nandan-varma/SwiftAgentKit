import Foundation
import SwiftSyntax

/// The parsed literal `CodingKeys` map for a struct.
struct CodingKeysMap {
    let wireKeysByName: [String: String]
    let cases: [(swiftName: String, wireKey: String, node: Syntax)]
}

/// Generates the `AISchemaRepresentable` extension for a struct or enum.
struct SchemaMacroGenerator {
    let attribute: AttributeSyntax
    let declaration: DeclGroupSyntax
    let type: TypeSyntax

    func generate() throws -> [ExtensionDeclSyntax] {
        if let arguments = attribute.arguments {
            throw SchemaMacroError(arguments, "The @Schema macro does not accept arguments.")
        }

        let schemaExpression: String
        if let structDecl = declaration.as(StructDeclSyntax.self) {
            schemaExpression = try structSchema(structDecl)
        } else if let enumDecl = declaration.as(EnumDeclSyntax.self) {
            schemaExpression = try enumSchema(enumDecl)
        } else {
            throw SchemaMacroError(
                declaration,
                "@Schema can only be attached to a struct or a String-backed enum."
            )
        }

        let access = accessModifier(of: declaration)
        var lines: [String] = []
        lines.append("extension \(type.trimmedDescription): AISchemaRepresentable {")
        lines.append("    \(access)static var aiSchema: Schema {")
        for line in schemaExpression.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append("        \(line)")
        }
        lines.append("    }")
        lines.append("}")
        return [try ExtensionDeclSyntax("\(raw: lines.joined(separator: "\n"))")]
    }

    // MARK: - Structs

    private func structSchema(_ decl: StructDeclSyntax) throws -> String {
        if let generics = decl.genericParameterClause {
            throw SchemaMacroError(
                generics,
                "Generic types are not supported by @Schema; use a concrete type or declare the schema manually."
            )
        }

        var codingKeys: CodingKeysMap?
        for member in decl.memberBlock.members {
            if let initializer = member.decl.as(InitializerDeclSyntax.self) {
                try checkCustomDecoder(initializer)
            }
            if let function = member.decl.as(FunctionDeclSyntax.self) {
                try checkCustomEncoder(function)
            }
            if let enumDecl = member.decl.as(EnumDeclSyntax.self), enumDecl.name.text == "CodingKeys" {
                guard codingKeys == nil else {
                    throw SchemaMacroError(
                        enumDecl,
                        "Multiple CodingKeys declarations are not supported by @Schema."
                    )
                }
                codingKeys = try parseCodingKeys(enumDecl)
            }
        }

        var properties: [StoredProperty] = []
        for member in decl.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self) else { continue }
            if isStatic(variable) { continue }
            for binding in variable.bindings {
                if isComputedProperty(binding) { continue }
                guard let pattern = binding.pattern.as(IdentifierPatternSyntax.self) else {
                    throw SchemaMacroError(
                        binding.pattern,
                        "Stored properties must use a simple identifier name for @Schema."
                    )
                }
                let name = pattern.identifier.text
                if !variable.attributes.isEmpty {
                    throw SchemaMacroError(
                        variable,
                        "Attributes on stored property '\(name)' are not supported by @Schema, including property wrappers."
                    )
                }
                guard let typeAnnotation = binding.typeAnnotation else {
                    throw SchemaMacroError(
                        binding,
                        "Stored property '\(name)' must declare an explicit type for @Schema."
                    )
                }
                properties.append(
                    StoredProperty(
                        name: name,
                        type: typeAnnotation.type,
                        description: docComment(from: variable)
                    )
                )
            }
        }

        if let codingKeys {
            let storedNames = Set(properties.map(\.name))
            for entry in codingKeys.cases where !storedNames.contains(entry.swiftName) {
                throw SchemaMacroError(
                    entry.node,
                    "CodingKeys case '\(entry.swiftName)' does not match any stored property."
                )
            }
        }

        let resolver = SchemaTypeResolver(declaringTypeName: decl.name.text)
        var entries: [String] = []
        for property in properties {
            let wireKey: String
            if let codingKeys {
                guard let mappedKey = codingKeys.wireKeysByName[property.name] else {
                    // Synthesized Codable skips stored properties that have no CodingKeys case.
                    continue
                }
                wireKey = mappedKey
            } else {
                wireKey = property.name
            }
            let resolved = try resolver.resolve(property.type)
            let propertyExpression: String
            if case .optional(let inner) = resolved {
                let innerExpression = described(inner.renderedSchema(), property.description)
                propertyExpression = ".optional(\(innerExpression))"
            } else {
                propertyExpression = ".required(\(described(resolved.renderedSchema(), property.description)))"
            }
            entries.append("\(swiftStringLiteral(wireKey)): \(propertyExpression)")
        }

        let objectExpression: String
        if entries.isEmpty {
            objectExpression = ".object([:])"
        } else {
            var lines = [".object(["]
            for entry in entries {
                lines.append("    \(entry),")
            }
            lines.append("])")
            objectExpression = lines.joined(separator: "\n")
        }
        return described(objectExpression, docComment(from: decl))
    }

    private func checkCustomDecoder(_ initializer: InitializerDeclSyntax) throws {
        guard let first = initializer.signature.parameterClause.parameters.first else { return }
        let parameterType = first.type.trimmedDescription
        if first.firstName.text == "from",
            parameterType == "Decoder" || parameterType == "any Decoder" || parameterType.hasSuffix(".Decoder")
        {
            throw SchemaMacroError(
                initializer,
                "Custom Codable decoding is not supported by @Schema; remove 'init(from:)' and let Swift synthesize Codable, or declare the schema manually."
            )
        }
    }

    private func checkCustomEncoder(_ function: FunctionDeclSyntax) throws {
        guard let first = function.signature.parameterClause.parameters.first else { return }
        let parameterType = first.type.trimmedDescription
        if function.name.text == "encode", first.firstName.text == "to",
            parameterType == "Encoder" || parameterType == "any Encoder" || parameterType.hasSuffix(".Encoder")
        {
            throw SchemaMacroError(
                function,
                "Custom Codable encoding is not supported by @Schema; remove 'encode(to:)' and let Swift synthesize Codable, or declare the schema manually."
            )
        }
    }

    private func parseCodingKeys(_ decl: EnumDeclSyntax) throws -> CodingKeysMap {
        if let generics = decl.genericParameterClause {
            throw SchemaMacroError(generics, "Generic CodingKeys declarations are not supported by @Schema.")
        }
        let inherited = decl.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        let hasString = inherited.contains { $0 == "String" || $0 == "Swift.String" }
        let hasCodingKey = inherited.contains { $0 == "CodingKey" || $0 == "Swift.CodingKey" }
        guard hasString, hasCodingKey else {
            throw SchemaMacroError(
                decl,
                "CodingKeys must be declared as 'enum CodingKeys: String, CodingKey' for @Schema."
            )
        }

        var wireKeysByName: [String: String] = [:]
        var cases: [(swiftName: String, wireKey: String, node: Syntax)] = []
        var seenNames = Set<String>()
        var seenWireKeys = Set<String>()
        for member in decl.memberBlock.members {
            if let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) {
                for element in caseDecl.elements {
                    if element.parameterClause != nil {
                        throw SchemaMacroError(element, "CodingKeys cases must not have associated values.")
                    }
                    let swiftName = element.name.text
                    let wireKey: String
                    if let raw = element.rawValue {
                        wireKey = try decodedStringLiteral(raw.value, purpose: "CodingKeys raw value")
                    } else {
                        wireKey = swiftName
                    }
                    guard seenNames.insert(swiftName).inserted else {
                        throw SchemaMacroError(element, "Duplicate CodingKeys case '\(swiftName)' is not supported by @Schema.")
                    }
                    guard seenWireKeys.insert(wireKey).inserted else {
                        throw SchemaMacroError(
                            element,
                            "Duplicate CodingKeys raw value '\(wireKey)' is not supported by @Schema."
                        )
                    }
                    wireKeysByName[swiftName] = wireKey
                    cases.append((swiftName, wireKey, Syntax(element)))
                }
            } else if member.decl.is(VariableDeclSyntax.self) || member.decl.is(FunctionDeclSyntax.self)
                || member.decl.is(InitializerDeclSyntax.self) || member.decl.is(SubscriptDeclSyntax.self)
            {
                throw SchemaMacroError(
                    member.decl,
                    "Custom CodingKeys implementations are not supported by @Schema; use literal string cases only."
                )
            }
        }
        return CodingKeysMap(wireKeysByName: wireKeysByName, cases: cases)
    }

    private func isStatic(_ variable: VariableDeclSyntax) -> Bool {
        variable.modifiers.contains { modifier in
            let name = modifier.name.text
            return name == "static" || name == "class"
        }
    }

    private func isComputedProperty(_ binding: PatternBindingSyntax) -> Bool {
        guard let accessorBlock = binding.accessorBlock else { return false }
        switch accessorBlock.accessors {
        case .getter:
            return true
        case .accessors(let accessors):
            for accessor in accessors {
                let specifier = accessor.accessorSpecifier.text
                if specifier != "willSet" && specifier != "didSet" {
                    return true
                }
            }
            return false
        }
    }

    // MARK: - Enums

    private func enumSchema(_ decl: EnumDeclSyntax) throws -> String {
        if let generics = decl.genericParameterClause {
            throw SchemaMacroError(
                generics,
                "Generic types are not supported by @Schema; use a concrete type or declare the schema manually."
            )
        }
        let inherited = decl.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        guard inherited.contains(where: { $0 == "String" || $0 == "Swift.String" }) else {
            throw SchemaMacroError(
                decl.name,
                "@Schema supports only String-backed enums; add ': String' as the enum's raw type."
            )
        }

        var rawValues: [String] = []
        var seen = Set<String>()
        for member in decl.memberBlock.members {
            if let initializer = member.decl.as(InitializerDeclSyntax.self) {
                try checkCustomDecoder(initializer)
            }
            if let function = member.decl.as(FunctionDeclSyntax.self) {
                try checkCustomEncoder(function)
            }
            guard let caseDecl = member.decl.as(EnumCaseDeclSyntax.self) else { continue }
            for element in caseDecl.elements {
                if element.parameterClause != nil {
                    throw SchemaMacroError(
                        element,
                        "Enum case '\(element.name.text)' has associated values, which @Schema does not support; use a String-backed enum or a struct."
                    )
                }
                let rawValue: String
                if let raw = element.rawValue {
                    rawValue = try decodedStringLiteral(
                        raw.value,
                        purpose: "Enum case '\(element.name.text)' raw value"
                    )
                } else {
                    rawValue = element.name.text
                }
                guard seen.insert(rawValue).inserted else {
                    throw SchemaMacroError(
                        element,
                        "Duplicate enum raw value '\(rawValue)' is not supported by @Schema."
                    )
                }
                rawValues.append(rawValue)
            }
        }
        guard !rawValues.isEmpty else {
            throw SchemaMacroError(
                decl.name,
                "Enum '\(decl.name.text)' must declare at least one case to derive a Schema."
            )
        }
        let list = rawValues.map(swiftStringLiteral).joined(separator: ", ")
        return described(".string(allowed: [\(list)])", docComment(from: decl))
    }

    // MARK: - Documentation

    private func described(_ expression: String, _ description: String?) -> String {
        guard let description else { return expression }
        return "\(expression).describe(\(swiftStringLiteral(description)))"
    }

    private func docComment(from node: some SyntaxProtocol) -> String? {
        var lines: [String] = []
        for piece in node.leadingTrivia.pieces {
            switch piece {
            case .docLineComment(let text):
                var line = text
                if line.hasPrefix("///") {
                    line.removeFirst(3)
                }
                if line.hasPrefix(" ") {
                    line.removeFirst()
                }
                lines.append(line)
            case .docBlockComment(let text):
                lines.append(contentsOf: parseDocBlock(text))
            default:
                break
            }
        }
        let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    private func parseDocBlock(_ text: String) -> [String] {
        var body = text
        if body.hasPrefix("/**") {
            body.removeFirst(3)
        }
        if body.hasSuffix("*/") {
            body.removeLast(2)
        }
        return body.split(separator: "\n", omittingEmptySubsequences: false).map { rawLine in
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("*") {
                line.removeFirst()
                if line.hasPrefix(" ") {
                    line.removeFirst()
                }
            }
            return line
        }
    }

    // MARK: - Access

    private func accessModifier(of declaration: some DeclGroupSyntax) -> String {
        var isPublic = false
        var isPackage = false
        for modifier in declaration.modifiers {
            switch modifier.name.text {
            case "public", "open":
                isPublic = true
            case "package":
                isPackage = true
            default:
                break
            }
        }
        if isPublic { return "public " }
        if isPackage { return "package " }
        return ""
    }
}

private struct StoredProperty {
    let name: String
    let type: TypeSyntax
    let description: String?
}