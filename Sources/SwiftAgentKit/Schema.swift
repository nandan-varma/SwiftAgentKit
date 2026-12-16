import Foundation

/// A string format constraint in the portable schema subset.
public enum SchemaFormat: String, Sendable, Hashable, Codable {
    /// An ISO-8601 / RFC 3339 date-time string such as `2026-12-15T09:30:00Z`.
    case dateTime = "date-time"
}

/// A property declaration inside a ``Schema/object(_:)`` schema.
public enum SchemaProperty: Sendable, Hashable {
    /// The property must be present (though its schema may allow `null` through ``Schema/nullable(_:)``).
    case required(Schema)
    /// The property may be absent or explicitly `null`.
    case optional(Schema)

    /// The schema applied to the property's value.
    public var schema: Schema {
        switch self {
        case .required(let schema), .optional(let schema):
            return schema
        }
    }

    /// Whether the property must be present in the object.
    public var isRequired: Bool {
        if case .required = self { return true }
        return false
    }
}

/// The supported, closed subset of JSON Schema as an algebraic value.
///
/// Objects are closed named-field objects: undeclared properties are rejected.
/// There are no implicit conversions, pattern constraints, arbitrary unions or
/// `$ref` resolution.
public indirect enum Schema: Sendable, Hashable {
    /// A string, optionally restricted to an allowed set, length bounds and a format.
    case string(allowed: [String]? = nil, minLength: Int? = nil, maxLength: Int? = nil, format: SchemaFormat? = nil)
    /// A JSON boolean.
    case boolean
    /// A finite JSON number, optionally bounded inclusively.
    case number(minimum: Double? = nil, maximum: Double? = nil)
    /// An exact integral JSON number, optionally bounded inclusively.
    case integer(minimum: Int? = nil, maximum: Int? = nil)
    /// A JSON array with an element schema and optional element-count bounds.
    case array(of: Schema, minItems: Int? = nil, maxItems: Int? = nil)
    /// A closed object with named required or optional properties.
    case object([String: SchemaProperty])
    /// A schema that additionally accepts JSON `null`.
    case nullable(Schema)
    /// A schema with a natural-language description attached as metadata.
    case described(String, Schema)

    /// Returns a schema with a natural-language description attached.
    ///
    /// Descriptions are sent to providers that support schema descriptions and are ignored
    /// during value validation. Calling this on an already described schema replaces its
    /// outer description.
    public func describe(_ description: String) -> Schema {
        if case .described(_, let inner) = self {
            return .described(description, inner)
        }
        return .described(description, self)
    }

    /// The natural-language description attached by ``describe(_:)``, if any.
    public var schemaDescription: String? {
        if case .described(let description, _) = self {
            return description
        }
        return nil
    }

    /// The schema without an outer ``described(_:_:)`` wrapper.
    public var underlyingSchema: Schema {
        if case .described(_, let inner) = self {
            return inner
        }
        return self
    }

    /// Validates the schema definition itself before any value or model call is made.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` when constraints are
    ///   contradictory, a value list is empty or duplicated, nesting is too deep, or
    ///   ``nullable(_:)`` wraps another ``nullable(_:)``.
    public func validateSchema() throws {
        try validateSchema(path: "", depth: 0)
    }

    /// Validates a JSON value against the schema and returns every issue found.
    ///
    /// The schema definition is validated first, so an invalid schema throws a configuration
    /// error rather than reporting misleading data issues.
    ///
    /// - Returns: An array of issues; empty when the value satisfies the schema.
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` when the schema itself
    ///   is invalid.
    public func validate(_ value: JSONValue) throws -> [ValidationIssue] {
        try validateSchema()
        var issues: [ValidationIssue] = []
        collectIssues(value: value, pointer: "", into: &issues)
        return issues
    }

    /// Validates a JSON value and throws a schema error containing all issues on failure.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/schema`` and ``AIError/issues`` populated
    ///   when validation finds at least one issue, or ``AIError/Kind/configuration`` for an
    ///   invalid schema definition.
    public func validateOrThrow(_ value: JSONValue) throws {
        let issues = try validate(value)
        guard let first = issues.first else { return }
        throw AIError(
            kind: .schema,
            message: "JSON value does not satisfy the schema.",
            path: first.pointer,
            issues: issues
        )
    }

    /// A standard JSON Schema document representing this schema.
    ///
    /// This is a lowering aid for providers. Adapt it further where a provider's strict mode
    /// requires different nullable or required-field encoding. Call ``validateSchema()`` first
    /// when the schema was not already checked.
    public var jsonSchema: JSONValue {
        switch self {
        case .string(let allowed, let minLength, let maxLength, let format):
            var object: [String: JSONValue] = ["type": .string("string")]
            if let allowed {
                object["enum"] = .array(allowed.map { .string($0) })
            }
            if let minLength {
                object["minLength"] = .number(Double(minLength))
            }
            if let maxLength {
                object["maxLength"] = .number(Double(maxLength))
            }
            if let format {
                object["format"] = .string(format.rawValue)
            }
            return .object(object)
        case .boolean:
            return .object(["type": .string("boolean")])
        case .number(let minimum, let maximum):
            var object: [String: JSONValue] = ["type": .string("number")]
            if let minimum {
                object["minimum"] = .number(minimum)
            }
            if let maximum {
                object["maximum"] = .number(maximum)
            }
            return .object(object)
        case .integer(let minimum, let maximum):
            var object: [String: JSONValue] = ["type": .string("integer")]
            if let minimum {
                object["minimum"] = .number(Double(minimum))
            }
            if let maximum {
                object["maximum"] = .number(Double(maximum))
            }
            return .object(object)
        case .array(let element, let minItems, let maxItems):
            var object: [String: JSONValue] = [
                "type": .string("array"),
                "items": element.jsonSchema,
            ]
            if let minItems {
                object["minItems"] = .number(Double(minItems))
            }
            if let maxItems {
                object["maxItems"] = .number(Double(maxItems))
            }
            return .object(object)
        case .object(let properties):
            var propertySchemas: [String: JSONValue] = [:]
            var required: [JSONValue] = []
            for key in properties.keys.sorted() {
                guard let property = properties[key] else { continue }
                propertySchemas[key] = property.schema.jsonSchema
                if property.isRequired {
                    required.append(.string(key))
                }
            }
            return .object([
                "type": .string("object"),
                "properties": .object(propertySchemas),
                "required": .array(required),
                "additionalProperties": .bool(false),
            ])
        case .nullable(let inner):
            return .object([
                "anyOf": .array([
                    inner.jsonSchema,
                    .object(["type": .string("null")]),
                ]),
            ])
        case .described(let description, let inner):
            let lowered = inner.jsonSchema
            guard case .object(var object) = lowered else {
                return lowered
            }
            object["description"] = .string(description)
            return .object(object)
        }
    }

    private func validateSchema(path: String, depth: Int) throws {
        guard depth <= 64 else {
            throw configurationError(path: path, reason: "schema nesting exceeds the maximum depth of 64")
        }
        let location = path.isEmpty ? "" : path
        switch self {
        case .string(let allowed, let minLength, let maxLength, _):
            if let allowed {
                guard !allowed.isEmpty else {
                    throw configurationError(path: location, reason: "allowed string values must not be empty")
                }
                guard Set(allowed).count == allowed.count else {
                    throw configurationError(path: location, reason: "allowed string values must be unique")
                }
            }
            if let minLength, minLength < 0 {
                throw configurationError(path: location, reason: "minLength must not be negative")
            }
            if let maxLength, maxLength < 0 {
                throw configurationError(path: location, reason: "maxLength must not be negative")
            }
            if let minLength, let maxLength, minLength > maxLength {
                throw configurationError(path: location, reason: "minLength must not exceed maxLength")
            }
        case .boolean:
            break
        case .number(let minimum, let maximum):
            if let minimum, !minimum.isFinite {
                throw configurationError(path: location, reason: "minimum must be finite")
            }
            if let maximum, !maximum.isFinite {
                throw configurationError(path: location, reason: "maximum must be finite")
            }
            if let minimum, let maximum, minimum > maximum {
                throw configurationError(path: location, reason: "minimum must not exceed maximum")
            }
        case .integer(let minimum, let maximum):
            if let minimum, let maximum, minimum > maximum {
                throw configurationError(path: location, reason: "minimum must not exceed maximum")
            }
        case .array(let element, let minItems, let maxItems):
            if let minItems, minItems < 0 {
                throw configurationError(path: location, reason: "minItems must not be negative")
            }
            if let maxItems, maxItems < 0 {
                throw configurationError(path: location, reason: "maxItems must not be negative")
            }
            if let minItems, let maxItems, minItems > maxItems {
                throw configurationError(path: location, reason: "minItems must not exceed maxItems")
            }
            try element.validateSchema(path: location + "/items", depth: depth + 1)
        case .object(let properties):
            for key in properties.keys.sorted() {
                guard let property = properties[key] else { continue }
                try property.schema.validateSchema(path: location + "/properties/" + Self.escapePointerToken(key), depth: depth + 1)
            }
        case .nullable(let inner):
            if case .nullable = inner {
                throw configurationError(path: location, reason: "nullable must not wrap another nullable schema")
            }
            try inner.validateSchema(path: location, depth: depth + 1)
        case .described(_, let inner):
            try inner.validateSchema(path: location, depth: depth + 1)
        }
    }

    private func collectIssues(value: JSONValue, pointer: String, into issues: inout [ValidationIssue]) {
        switch self {
        case .nullable(let inner):
            if case .null = value { return }
            inner.collectIssues(value: value, pointer: pointer, into: &issues)

        case .described(_, let inner):
            inner.collectIssues(value: value, pointer: pointer, into: &issues)

        case .string(let allowed, let minLength, let maxLength, let format):
            guard case .string(let string) = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "string", actual: value.typeName)))
                return
            }
            if let allowed, !allowed.contains(string) {
                issues.append(ValidationIssue(pointer: pointer, code: .notAllowed))
            }
            let length = string.unicodeScalars.count
            if let minLength, length < minLength {
                issues.append(ValidationIssue(pointer: pointer, code: .minLength(minLength)))
            }
            if let maxLength, length > maxLength {
                issues.append(ValidationIssue(pointer: pointer, code: .maxLength(maxLength)))
            }
            if let format, !Self.matches(string, format: format) {
                issues.append(ValidationIssue(pointer: pointer, code: .invalidFormat(format.rawValue)))
            }

        case .boolean:
            guard case .bool = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "boolean", actual: value.typeName)))
                return
            }

        case .number(let minimum, let maximum):
            guard case .number(let number) = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "number", actual: value.typeName)))
                return
            }
            guard number.isFinite else {
                issues.append(ValidationIssue(pointer: pointer, code: .nonFiniteNumber))
                return
            }
            if let minimum, number < minimum {
                issues.append(ValidationIssue(pointer: pointer, code: .minimum(minimum)))
            }
            if let maximum, number > maximum {
                issues.append(ValidationIssue(pointer: pointer, code: .maximum(maximum)))
            }

        case .integer(let minimum, let maximum):
            guard case .number(let number) = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "integer", actual: value.typeName)))
                return
            }
            guard number.isFinite else {
                issues.append(ValidationIssue(pointer: pointer, code: .nonFiniteNumber))
                return
            }
            guard number.rounded(.towardZero) == number, abs(number) <= JSONValue.maxSupportedNumberMagnitude else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "integer", actual: "number")))
                return
            }
            if let minimum, number < Double(minimum) {
                issues.append(ValidationIssue(pointer: pointer, code: .minimum(Double(minimum))))
            }
            if let maximum, number > Double(maximum) {
                issues.append(ValidationIssue(pointer: pointer, code: .maximum(Double(maximum))))
            }

        case .array(let element, let minItems, let maxItems):
            guard case .array(let elements) = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "array", actual: value.typeName)))
                return
            }
            if let minItems, elements.count < minItems {
                issues.append(ValidationIssue(pointer: pointer, code: .minItems(minItems)))
            }
            if let maxItems, elements.count > maxItems {
                issues.append(ValidationIssue(pointer: pointer, code: .maxItems(maxItems)))
            }
            for (index, item) in elements.enumerated() {
                element.collectIssues(value: item, pointer: pointer + "/\(index)", into: &issues)
            }

        case .object(let properties):
            guard case .object(let members) = value else {
                issues.append(ValidationIssue(pointer: pointer, code: .typeMismatch(expected: "object", actual: value.typeName)))
                return
            }
            for key in properties.keys.sorted() {
                guard let property = properties[key] else { continue }
                let childPointer = pointer + "/" + Self.escapePointerToken(key)
                guard let member = members[key] else {
                    if property.isRequired {
                        issues.append(ValidationIssue(pointer: childPointer, code: .required))
                    }
                    continue
                }
                if case .null = member, !property.isRequired {
                    continue
                }
                property.schema.collectIssues(value: member, pointer: childPointer, into: &issues)
            }
            for key in members.keys.sorted() where properties[key] == nil {
                issues.append(ValidationIssue(pointer: pointer + "/" + Self.escapePointerToken(key), code: .additionalProperty))
            }
        }
    }

    private func configurationError(path: String, reason: String) -> AIError {
        let location = path.isEmpty ? "/" : path
        return AIError(kind: .configuration, message: "Invalid schema at \(location): \(reason).", path: location)
    }

    /// Escapes a single JSON Pointer reference token.
    public static func escapePointerToken(_ token: String) -> String {
        token.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }

    private static func matches(_ string: String, format: SchemaFormat) -> Bool {
        switch format {
        case .dateTime:
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: string) != nil
        }
    }
}