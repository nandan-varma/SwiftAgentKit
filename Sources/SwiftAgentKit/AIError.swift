import Foundation

/// The phase in which a run exceeded its overall deadline.
public enum TimeoutPhase: String, Sendable, Hashable, Codable, CaseIterable {
    /// Waiting for or reading from the model transport.
    case model
    /// Consuming a streamed model response.
    case stream
    /// Sleeping between retry attempts.
    case backoff
    /// Waiting for an application tool to finish.
    case tool
    /// A transport-level timeout reported by the HTTP layer.
    case transport
}

/// A single validation problem found while checking a JSON value against a ``Schema``.
public struct ValidationIssue: Sendable, Hashable, Codable, CustomStringConvertible {
    /// Stable, data-free category for a validation problem.
    public enum Code: Sendable, Hashable, Codable {
        /// The value had a different JSON type than the schema requires.
        case typeMismatch(expected: String, actual: String)
        /// A required object property was absent.
        case required
        /// An object contained a property that is not declared by the schema.
        case additionalProperty
        /// A string was not one of the allowed values.
        case notAllowed
        /// A string was shorter than the schema minimum.
        case minLength(Int)
        /// A string was longer than the schema maximum.
        case maxLength(Int)
        /// A number was below the schema minimum.
        case minimum(Double)
        /// A number was above the schema maximum.
        case maximum(Double)
        /// An array had fewer elements than the schema minimum.
        case minItems(Int)
        /// An array had more elements than the schema maximum.
        case maxItems(Int)
        /// A number was NaN or infinite.
        case nonFiniteNumber
        /// A string did not match the schema format.
        case invalidFormat(String)
    }

    /// JSON Pointer to the failing value, relative to the validated root (empty for the root).
    public let pointer: String
    /// Stable reason code describing the failure without echoing the input value.
    public let code: Code

    /// Creates a validation issue for a JSON Pointer and reason code.
    public init(pointer: String, code: Code) {
        self.pointer = pointer
        self.code = code
    }

    /// A safe, human-readable description of the reason code.
    public var message: String {
        switch code {
        case .typeMismatch(let expected, let actual):
            return "Expected \(expected) but found \(actual)."
        case .required:
            return "Required property is missing."
        case .additionalProperty:
            return "Property is not allowed by the schema."
        case .notAllowed:
            return "Value is not one of the allowed values."
        case .minLength(let minimum):
            return "String is shorter than the minimum length of \(minimum)."
        case .maxLength(let maximum):
            return "String is longer than the maximum length of \(maximum)."
        case .minimum(let minimum):
            return "Number is less than the minimum of \(minimum)."
        case .maximum(let maximum):
            return "Number is greater than the maximum of \(maximum)."
        case .minItems(let minimum):
            return "Array has fewer than \(minimum) items."
        case .maxItems(let maximum):
            return "Array has more than \(maximum) items."
        case .nonFiniteNumber:
            return "Number must be finite."
        case .invalidFormat(let format):
            return "String is not a valid \(format) value."
        }
    }

    /// A compact description combining the pointer and the safe message.
    public var description: String {
        let location = pointer.isEmpty ? "/" : pointer
        return "\(location): \(message)"
    }
}

/// The single, inspectable error type thrown by SwiftAgentKit.
///
/// Errors carry a stable kind and optional non-sensitive context. Raw provider
/// payloads, prompts, credentials and tool arguments are never included in the
/// default description.
public struct AIError: Error, Sendable, Hashable, LocalizedError, CustomStringConvertible, CustomDebugStringConvertible {
    /// Stable categories of SDK, provider and validation failures.
    public enum Kind: Sendable, Hashable {
        /// Invalid SDK or provider configuration.
        case configuration
        /// The model or provider does not support a requested feature.
        case unsupportedCapability
        /// The provider returned a non-success HTTP status.
        case providerStatus(Int)
        /// The provider rejected credentials.
        case providerAuthentication
        /// The provider reported a quota or rate-limit rejection that is not transient.
        case providerQuota
        /// The provider rejected the request with a provider-specific error.
        case providerRejected
        /// A network or transport failure occurred.
        case transport
        /// The run exceeded its deadline or an idle timeout.
        case timeout(TimeoutPhase)
        /// A provider response or stream violated the SDK protocol contract.
        case malformedProtocol
        /// JSON text could not be parsed or encoded under the supported limits.
        case invalidJSON
        /// A JSON value did not satisfy its schema.
        case schema
        /// A validated JSON value could not be decoded into the requested Decodable type.
        case decoding
        /// The model refused the request.
        case refusal
        /// Structured output was truncated or otherwise incomplete.
        case incompleteObject
        /// A stream buffer or parser limit was exceeded.
        case streamCapacity
        /// A single-consumer stream was iterated a second time.
        case streamConsumed
    }

    /// Stable category of the failure.
    public let kind: Kind
    /// Safe, human-readable summary. Never contains raw provider payloads.
    public let message: String
    /// Provider identifier when known.
    public let providerID: String?
    /// Model identifier when known.
    public let modelID: String?
    /// Provider request identifier when known and safe to expose.
    public let requestID: String?
    /// JSON Pointer or schema path associated with the failure when known.
    public let path: String?
    /// Schema validation issues when the failure came from schema validation.
    public let issues: [ValidationIssue]
    /// Server-requested delay before retrying, when the provider supplied one.
    public let retryAfter: Duration?
    private let retryableOverride: Bool?

    /// Creates an error with a stable kind and safe context.
    public init(
        kind: Kind,
        message: String,
        providerID: String? = nil,
        modelID: String? = nil,
        requestID: String? = nil,
        path: String? = nil,
        issues: [ValidationIssue] = [],
        retryAfter: Duration? = nil,
        retryable: Bool? = nil
    ) {
        self.kind = kind
        self.message = message
        self.providerID = providerID
        self.modelID = modelID
        self.requestID = requestID
        self.path = path
        self.issues = issues
        self.retryAfter = retryAfter
        self.retryableOverride = retryable
    }

    /// Provider HTTP status code when the kind is ``Kind/providerStatus(_:)``.
    public var statusCode: Int? {
        if case .providerStatus(let code) = kind {
            return code
        }
        return nil
    }

    /// HTTP status codes that are treated as transient by the default retry policy.
    public static let retryableStatusCodes: Set<Int> = [408, 425, 429, 500, 502, 503, 504, 529]

    /// Whether the default retry policy may retry a model call that failed with this error.
    public var isRetryable: Bool {
        if let retryableOverride {
            return retryableOverride
        }
        switch kind {
        case .transport:
            return true
        case .providerStatus(let code):
            return Self.retryableStatusCodes.contains(code)
        default:
            return false
        }
    }

    /// A stable, data-free label for the kind, suitable for telemetry and logs.
    public var kindLabel: String {
        switch kind {
        case .configuration: return "configuration"
        case .unsupportedCapability: return "unsupportedCapability"
        case .providerStatus(let code): return "providerStatus(\(code))"
        case .providerAuthentication: return "providerAuthentication"
        case .providerQuota: return "providerQuota"
        case .providerRejected: return "providerRejected"
        case .transport: return "transport"
        case .timeout(let phase): return "timeout(\(phase.rawValue))"
        case .malformedProtocol: return "malformedProtocol"
        case .invalidJSON: return "invalidJSON"
        case .schema: return "schema"
        case .decoding: return "decoding"
        case .refusal: return "refusal"
        case .incompleteObject: return "incompleteObject"
        case .streamCapacity: return "streamCapacity"
        case .streamConsumed: return "streamConsumed"
        }
    }

    /// A redacted, human-readable description of the error and its safe context.
    public var description: String {
        var parts: [String] = ["AIError[\(kindLabel)]: \(message)"]
        if let providerID {
            parts.append("provider=\(providerID)")
        }
        if let modelID {
            parts.append("model=\(modelID)")
        }
        if let requestID {
            parts.append("request=\(requestID)")
        }
        if let path, !path.isEmpty {
            parts.append("path=\(path)")
        }
        return parts.joined(separator: " ")
    }

    /// A localized description equal to ``description``.
    public var errorDescription: String? {
        description
    }

    /// A debug description equal to ``description``; raw payloads are never stored.
    public var debugDescription: String {
        description
    }

    package func addingContext(providerID: String?, modelID: String?, requestID: String? = nil) -> AIError {
        let resolvedProvider = self.providerID ?? providerID
        let resolvedModel = self.modelID ?? modelID
        let resolvedRequest = self.requestID ?? requestID
        if resolvedProvider == self.providerID, resolvedModel == self.modelID, resolvedRequest == self.requestID {
            return self
        }
        return AIError(
            kind: kind,
            message: message,
            providerID: resolvedProvider,
            modelID: resolvedModel,
            requestID: resolvedRequest,
            path: path,
            issues: issues,
            retryAfter: retryAfter,
            retryable: retryableOverride
        )
    }
}