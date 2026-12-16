#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit

/// Lowers the portable Schema subset into Apple Foundation Models guided-generation schemas.
///
/// Only constraints that Apple guided generation can enforce natively are accepted. Unsupported
/// constraints fail before a model call with an AIError whose kind is unsupportedCapability and
/// whose message names the keyword and JSON Pointer.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum FoundationModelSchemaLowering {
    /// Lowers a validated portable schema to a guided-generation schema.
    ///
    /// - Parameters:
    ///   - schema: Portable schema to lower.
    ///   - name: Optional structured-output name used for the root schema title.
    ///   - identity: Model identity added to errors.
    /// - Returns: A native GenerationSchema representing the supported subset.
    /// - Throws: AIError with kind unsupportedCapability for constraints that cannot be expressed,
    ///   or configuration for an invalid schema.
    static func lower(_ schema: Schema, name: String?, identity: ModelIdentity) throws -> GenerationSchema {
        do {
            try schema.validateSchema()
        } catch let error as AIError {
            throw error.withContext(identity)
        }
        let rootName = name.map { identifier(from: $0, fallback: "Output") } ?? "Output"
        var context = Context(identity: identity)
        let root = try context.lower(schema, path: "", preferredName: rootName)
        do {
            return try GenerationSchema(root: root, dependencies: [])
        } catch {
            throw AIError(
                kind: .configuration,
                message: "Apple Foundation Models rejected the lowered schema: \(error.localizedDescription)",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }

    /// Converts a schema path and keyword into an unsupported-capability error.
    static func unsupported(keyword: String, path: String, identity: ModelIdentity) -> AIError {
        let location = path.isEmpty ? "/" : path
        return AIError(
            kind: .unsupportedCapability,
            message: "Apple Foundation Models guided generation does not support the '\(keyword)' constraint at \(location).",
            providerID: identity.providerID,
            modelID: identity.modelID,
            path: path
        )
    }

    /// Splits an optional outer description from a schema node.
    static func splitDescription(_ schema: Schema) -> (description: String?, schema: Schema) {
        var current = schema
        var description: String?
        while case .described(let value, let inner) = current {
            description = value
            current = inner
        }
        return (description, current)
    }

    /// Builds a readable, identifier-safe schema name from arbitrary text.
    static func identifier(from raw: String, fallback: String) -> String {
        var words: [String] = []
        var current = ""
        for scalar in raw.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        var result = words.map { word -> String in
            let first = word.prefix(1).uppercased()
            return first + String(word.dropFirst())
        }.joined()
        if result.isEmpty {
            result = fallback
        }
        guard let firstScalar = result.unicodeScalars.first else {
            return fallback
        }
        if !CharacterSet.letters.contains(firstScalar) {
            result = "Schema" + result
        }
        if result.count > 64 {
            result = String(result.prefix(64))
        }
        return result
    }

    private struct Context {
        let identity: ModelIdentity
        private var usedNames: Set<String> = []

        init(identity: ModelIdentity) {
            self.identity = identity
        }

        mutating func lower(_ schema: Schema, path: String, preferredName: String) throws -> DynamicGenerationSchema {
            let split = FoundationModelSchemaLowering.splitDescription(schema)
            switch split.schema {
            case .string(let allowed, let minLength, let maxLength, let format):
                if minLength != nil {
                    throw FoundationModelSchemaLowering.unsupported(keyword: "minLength", path: path, identity: identity)
                }
                if maxLength != nil {
                    throw FoundationModelSchemaLowering.unsupported(keyword: "maxLength", path: path, identity: identity)
                }
                var guides: [GenerationGuide<String>] = []
                if let allowed {
                    guides.append(.anyOf(allowed))
                }
                if format == .dateTime {
                    guides.append(.pattern(#/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(Z|[+-]\d{2}:\d{2})/#))
                }
                return DynamicGenerationSchema(type: String.self, guides: guides)
            case .boolean:
                return DynamicGenerationSchema(type: Bool.self)
            case .number(let minimum, let maximum):
                var guides: [GenerationGuide<Double>] = []
                if let minimum {
                    guides.append(.minimum(minimum))
                }
                if let maximum {
                    guides.append(.maximum(maximum))
                }
                return DynamicGenerationSchema(type: Double.self, guides: guides)
            case .integer(let minimum, let maximum):
                var guides: [GenerationGuide<Int>] = []
                if let minimum {
                    guides.append(.minimum(minimum))
                }
                if let maximum {
                    guides.append(.maximum(maximum))
                }
                return DynamicGenerationSchema(type: Int.self, guides: guides)
            case .array(let element, let minItems, let maxItems):
                let item = try lower(element, path: path + "/items", preferredName: preferredName + "Item")
                return DynamicGenerationSchema(arrayOf: item, minimumElements: minItems, maximumElements: maxItems)
            case .object(let properties):
                let schemaName = uniqueName(preferredName)
                var loweredProperties: [DynamicGenerationSchema.Property] = []
                for key in properties.keys.sorted() {
                    guard let property = properties[key] else { continue }
                    let propertyPath = path + "/" + Schema.escapePointerToken(key)
                    let keyName = FoundationModelSchemaLowering.identifier(from: key, fallback: "Field")
                    let propertySplit = FoundationModelSchemaLowering.splitDescription(property.schema)
                    let propertySchema = try lower(
                        propertySplit.schema,
                        path: propertyPath,
                        preferredName: schemaName + keyName
                    )
                    loweredProperties.append(
                        DynamicGenerationSchema.Property(
                            name: key,
                            description: propertySplit.description,
                            schema: propertySchema,
                            isOptional: !property.isRequired
                        )
                    )
                }
                return DynamicGenerationSchema(
                    name: schemaName,
                    description: split.description,
                    properties: loweredProperties
                )
            case .nullable(let inner):
                #if compiler(>=6.4)
                if #available(iOS 26.4, macOS 26.4, visionOS 26.4, *) {
                    let innerSchema = try lower(inner, path: path, preferredName: preferredName)
                    let schemaName = uniqueName("Nullable" + preferredName)
                    return DynamicGenerationSchema(name: schemaName, anyOf: [innerSchema, .null])
                }
                #endif
                let location = path.isEmpty ? "/" : path
                throw AIError(
                    kind: .unsupportedCapability,
                    message: "Apple Foundation Models guided generation supports nullable schemas only on iOS or macOS 26.4 or newer (at \(location)).",
                    providerID: identity.providerID,
                    modelID: identity.modelID,
                    path: path
                )
            case .described:
                return try lower(split.schema, path: path, preferredName: preferredName)
            }
        }

        private mutating func uniqueName(_ preferred: String) -> String {
            if usedNames.insert(preferred).inserted {
                return preferred
            }
            var suffix = 2
            while true {
                let candidate = "\(preferred)_\(suffix)"
                if usedNames.insert(candidate).inserted {
                    return candidate
                }
                suffix += 1
            }
        }
    }
}

/// Converts Apple generated content into portable JSONValue values.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum FoundationModelContent {
    /// Converts generated content recursively while enforcing portable JSON number limits.
    ///
    /// - Parameters:
    ///   - content: Generated content, complete or partial.
    ///   - identity: Model identity added to errors.
    /// - Returns: A strict portable JSON value.
    /// - Throws: AIError with kind malformedProtocol when generated content cannot be represented
    ///   as supported JSON.
    static func jsonValue(from content: GeneratedContent, identity: ModelIdentity) throws -> JSONValue {
        switch content.kind {
        case .null:
            return .null
        case .bool(let value):
            return .bool(value)
        case .number(let value):
            guard value.isFinite, abs(value) <= JSONValue.maxSupportedNumberMagnitude else {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Apple Foundation Models returned a number outside the supported JSON range.",
                    providerID: identity.providerID,
                    modelID: identity.modelID
                )
            }
            return .number(value)
        case .string(let value):
            return .string(value)
        case .array(let elements):
            return .array(try elements.map { try jsonValue(from: $0, identity: identity) })
        case .structure(let properties, let orderedKeys):
            var object: [String: JSONValue] = [:]
            var seen = Set<String>()
            for key in orderedKeys where seen.insert(key).inserted {
                if let child = properties[key] {
                    object[key] = try jsonValue(from: child, identity: identity)
                }
            }
            for key in properties.keys.sorted() where !seen.contains(key) {
                if let child = properties[key] {
                    object[key] = try jsonValue(from: child, identity: identity)
                }
            }
            return .object(object)
        @unknown default:
            throw AIError(
                kind: .malformedProtocol,
                message: "Apple Foundation Models returned an unrecognized generated-content kind.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }

    /// Encodes generated content as compact, deterministic JSON text.
    ///
    /// - Parameters:
    ///   - content: Generated content, complete or partial.
    ///   - identity: Model identity added to errors.
    /// - Returns: Compact JSON text with sorted object keys.
    /// - Throws: AIError when the content cannot be represented as JSON.
    static func jsonText(from content: GeneratedContent, identity: ModelIdentity) throws -> String {
        let value = try jsonValue(from: content, identity: identity)
        return try encode(value, identity: identity)
    }

    /// Encodes an already converted JSON value with sorted keys and model context on errors.
    static func encode(_ value: JSONValue, identity: ModelIdentity) throws -> String {
        do {
            return try value.encodedString(sortedKeys: true)
        } catch let error as AIError {
            throw error.withContext(identity)
        }
    }
}

@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
extension AIError {
    /// Returns a copy with provider and model context filled in when missing.
    func withContext(_ identity: ModelIdentity) -> AIError {
        if providerID != nil && modelID != nil {
            return self
        }
        return AIError(
            kind: kind,
            message: message,
            providerID: providerID ?? identity.providerID,
            modelID: modelID ?? identity.modelID,
            requestID: requestID,
            path: path,
            issues: issues,
            retryAfter: retryAfter
        )
    }
}
#endif
