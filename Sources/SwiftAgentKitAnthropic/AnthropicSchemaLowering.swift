import Foundation
import SwiftAgentKit

/// Shared limits Anthropic applies to strict schemas in one request.
struct AnthropicStrictSchemaBudget: Sendable, Equatable {
    /// Maximum optional properties across all strict schemas in a request.
    static let maxOptionalProperties = 24
    /// Maximum parameters that use `anyOf` across all strict schemas in a request.
    static let maxUnionProperties = 16
    /// Maximum number of tools with `strict: true` in a request.
    static let maxStrictTools = 20

    /// Optional object properties seen so far.
    var optionalProperties = 0
    /// Nullable schema nodes seen so far, each lowered to `anyOf`.
    var unionProperties = 0

    /// Whether the accumulated counts exceed Anthropic's documented limits.
    var exceedsLimits: Bool {
        optionalProperties > Self.maxOptionalProperties || unionProperties > Self.maxUnionProperties
    }
}

/// Lowers the portable schema subset to Anthropic's strict JSON Schema dialect.
///
/// Anthropic's strict schemas reject numeric bounds, string length bounds and array bounds
/// beyond `minItems` of 0 or 1. Those schemas fail before transport rather than silently
/// weakening the requested guarantee.
enum AnthropicSchemaLowering {
    /// Lowers a schema for a structured-output request or throws when it cannot be expressed.
    static func strictSchema(from schema: Schema, identity: ModelIdentity) throws -> JSONValue {
        var budget = AnthropicStrictSchemaBudget()
        let lowered = try lower(schema, path: "", budget: &budget, identity: identity)
        if let budgetError = budgetError(for: budget, identity: identity) {
            throw budgetError
        }
        return lowered
    }

    /// Attempts to lower a tool schema within the shared strict budget, returning `nil` when not possible.
    ///
    /// A `nil` result leaves the budget unchanged. Unsupported tool schemas are sent as advisory
    /// non-strict schemas and still pass through local SDK validation before any tool executes.
    static func strictSchemaIfSupported(
        from schema: Schema,
        budget: inout AnthropicStrictSchemaBudget,
        identity: ModelIdentity
    ) throws -> JSONValue? {
        var trial = budget
        do {
            let lowered = try lower(schema, path: "", budget: &trial, identity: identity)
            guard !trial.exceedsLimits else { return nil }
            budget = trial
            return lowered
        } catch let error as AIError {
            if case .unsupportedCapability = error.kind {
                return nil
            }
            throw error
        }
    }

    private static func lower(
        _ schema: Schema,
        path: String,
        budget: inout AnthropicStrictSchemaBudget,
        identity: ModelIdentity
    ) throws -> JSONValue {
        switch schema {
        case .string(let allowed, let minLength, let maxLength, let format):
            if minLength != nil {
                throw unsupported("minLength", at: path, identity: identity)
            }
            if maxLength != nil {
                throw unsupported("maxLength", at: path, identity: identity)
            }
            var object: [String: JSONValue] = ["type": .string("string")]
            if let allowed {
                object["enum"] = .array(allowed.map { .string($0) })
            }
            if let format {
                object["format"] = .string(format.rawValue)
            }
            return .object(object)

        case .boolean:
            return .object(["type": .string("boolean")])

        case .number(let minimum, let maximum):
            if minimum != nil {
                throw unsupported("minimum", at: path, identity: identity)
            }
            if maximum != nil {
                throw unsupported("maximum", at: path, identity: identity)
            }
            return .object(["type": .string("number")])

        case .integer(let minimum, let maximum):
            if minimum != nil {
                throw unsupported("minimum", at: path, identity: identity)
            }
            if maximum != nil {
                throw unsupported("maximum", at: path, identity: identity)
            }
            return .object(["type": .string("integer")])

        case .array(let element, let minItems, let maxItems):
            if maxItems != nil {
                throw unsupported("maxItems", at: path, identity: identity)
            }
            if let minItems, minItems > 1 {
                throw unsupported("minItems", at: path, identity: identity)
            }
            let items = try lower(element, path: childPath(path, "items"), budget: &budget, identity: identity)
            var object: [String: JSONValue] = [
                "type": .string("array"),
                "items": items,
            ]
            if minItems == 1 {
                object["minItems"] = .number(1)
            }
            return .object(object)

        case .object(let properties):
            var propertySchemas: [String: JSONValue] = [:]
            var required: [JSONValue] = []
            for key in properties.keys.sorted() {
                guard let property = properties[key] else { continue }
                let propertyPath = childPath(childPath(path, "properties"), key)
                switch property {
                case .required(let propertySchema):
                    required.append(.string(key))
                    propertySchemas[key] = try lower(propertySchema, path: propertyPath, budget: &budget, identity: identity)
                case .optional(let propertySchema):
                    budget.optionalProperties += 1
                    propertySchemas[key] = try lower(propertySchema, path: propertyPath, budget: &budget, identity: identity)
                }
            }
            return .object([
                "type": .string("object"),
                "properties": .object(propertySchemas),
                "required": .array(required),
                "additionalProperties": .bool(false),
            ])

        case .nullable(let inner):
            budget.unionProperties += 1
            let loweredInner = try lower(inner, path: path, budget: &budget, identity: identity)
            return .object([
                "anyOf": .array([
                    loweredInner,
                    .object(["type": .string("null")]),
                ]),
            ])

        case .described(let description, let inner):
            let lowered = try lower(inner, path: path, budget: &budget, identity: identity)
            guard case .object(var object) = lowered else {
                return lowered
            }
            object["description"] = .string(description)
            return .object(object)
        }
    }

    private static func budgetError(for budget: AnthropicStrictSchemaBudget, identity: ModelIdentity) -> AIError? {
        if budget.optionalProperties > AnthropicStrictSchemaBudget.maxOptionalProperties {
            return AnthropicErrors.unsupported(
                "Anthropic strict schemas allow at most \(AnthropicStrictSchemaBudget.maxOptionalProperties) optional properties per request.",
                identity: identity
            )
        }
        if budget.unionProperties > AnthropicStrictSchemaBudget.maxUnionProperties {
            return AnthropicErrors.unsupported(
                "Anthropic strict schemas allow at most \(AnthropicStrictSchemaBudget.maxUnionProperties) nullable (anyOf) properties per request.",
                identity: identity
            )
        }
        return nil
    }

    private static func unsupported(_ keyword: String, at path: String, identity: ModelIdentity) -> AIError {
        let location = path.isEmpty ? "/" : path
        return AnthropicErrors.unsupported(
            "Anthropic strict schemas do not support the \(keyword) keyword at \(location).",
            identity: identity,
            path: location
        )
    }

    private static func childPath(_ path: String, _ token: String) -> String {
        path + "/" + Schema.escapePointerToken(token)
    }
}
