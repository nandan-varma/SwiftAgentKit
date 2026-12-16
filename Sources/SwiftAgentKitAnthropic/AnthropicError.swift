import Foundation
import SwiftAgentKit

/// Builds typed, redacted Anthropic errors with provider and model context.
enum AnthropicErrors {
    /// Creates an Anthropic error carrying provider and model identity.
    static func error(
        kind: AIError.Kind,
        message: String,
        identity: ModelIdentity,
        requestID: String? = nil,
        path: String? = nil,
        retryAfter: Duration? = nil
    ) -> AIError {
        AIError(
            kind: kind,
            message: message,
            providerID: identity.providerID,
            modelID: identity.modelID,
            requestID: requestID,
            path: path,
            retryAfter: retryAfter
        )
    }

    /// Creates a configuration error for an invalid provider or request setting.
    static func configuration(_ message: String, identity: ModelIdentity, path: String? = nil) -> AIError {
        error(kind: .configuration, message: message, identity: identity, path: path)
    }

    /// Creates an unsupported-capability error for a request the adapter cannot express.
    static func unsupported(_ message: String, identity: ModelIdentity, path: String? = nil) -> AIError {
        error(kind: .unsupportedCapability, message: message, identity: identity, path: path)
    }

    /// Creates a malformed-protocol error for an invalid Anthropic response or stream.
    static func protocolError(_ message: String, identity: ModelIdentity, requestID: String? = nil, path: String? = nil) -> AIError {
        error(kind: .malformedProtocol, message: message, identity: identity, requestID: requestID, path: path)
    }

    /// Fills in missing provider, model and request context without changing the error kind.
    static func context(_ error: any Error, identity: ModelIdentity, requestID: String? = nil) -> any Error {
        if error is CancellationError {
            return error
        }
        guard let aiError = error as? AIError else {
            return AIError(
                kind: .transport,
                message: "The Anthropic request failed.",
                providerID: identity.providerID,
                modelID: identity.modelID,
                requestID: requestID
            )
        }
        if aiError.providerID != nil, aiError.modelID != nil, requestID == nil || aiError.requestID != nil {
            return aiError
        }
        return AIError(
            kind: aiError.kind,
            message: aiError.message,
            providerID: aiError.providerID ?? identity.providerID,
            modelID: aiError.modelID ?? identity.modelID,
            requestID: aiError.requestID ?? requestID,
            path: aiError.path,
            issues: aiError.issues,
            retryAfter: aiError.retryAfter
        )
    }

    /// Maps a non-success HTTP response from the Messages API to a safe, inspectable error.
    static func httpStatus(statusCode: Int, headers: HTTPHeaders, body: Data, identity: ModelIdentity) -> AIError {
        let requestID = headers["request-id"]
        let retryAfter = retryAfter(from: headers)
        let errorType = providerErrorType(from: body)
        let kind: AIError.Kind
        let message: String
        if errorType == "billing_error" {
            kind = .providerQuota
            message = "Anthropic reported a billing or quota error."
        } else if statusCode == 401 {
            kind = .providerAuthentication
            message = "Anthropic rejected the API key."
        } else if statusCode == 429 {
            kind = .providerStatus(429)
            message = "Anthropic rate limit exceeded."
        } else if statusCode == 529 || errorType == "overloaded_error" {
            kind = .providerStatus(529)
            message = "Anthropic is overloaded; retry the request later."
        } else {
            kind = .providerStatus(statusCode)
            if let errorType {
                message = "Anthropic request failed with HTTP \(statusCode) (\(errorType))."
            } else {
                message = "Anthropic request failed with HTTP \(statusCode)."
            }
        }
        return error(
            kind: kind,
            message: message,
            identity: identity,
            requestID: requestID,
            retryAfter: retryAfter
        )
    }

    /// Maps an in-stream Anthropic error event to a typed error without exposing its message payload.
    static func streamError(type: String, identity: ModelIdentity, requestID: String?) -> AIError {
        let label = safeToken(type)
        switch type {
        case "overloaded_error":
            return error(kind: .providerStatus(529), message: "Anthropic is overloaded; retry the request later.", identity: identity, requestID: requestID)
        case "rate_limit_error":
            return error(kind: .providerStatus(429), message: "Anthropic rate limit exceeded.", identity: identity, requestID: requestID)
        case "api_error":
            return error(kind: .providerStatus(500), message: "Anthropic reported an internal API error.", identity: identity, requestID: requestID)
        case "authentication_error":
            return error(kind: .providerAuthentication, message: "Anthropic rejected the API key.", identity: identity, requestID: requestID)
        case "billing_error":
            return error(kind: .providerQuota, message: "Anthropic reported a billing or quota error.", identity: identity, requestID: requestID)
        case "permission_error":
            return error(kind: .providerRejected, message: "Anthropic reported a permission error.", identity: identity, requestID: requestID)
        case "timeout_error":
            return error(kind: .timeout(.stream), message: "Anthropic reported a timeout.", identity: identity, requestID: requestID)
        case "invalid_request_error", "not_found_error", "request_too_large":
            if let label {
                return error(kind: .providerRejected, message: "Anthropic rejected the request (\(label)).", identity: identity, requestID: requestID)
            }
            return error(kind: .providerRejected, message: "Anthropic rejected the request.", identity: identity, requestID: requestID)
        default:
            if let label {
                return error(kind: .providerRejected, message: "Anthropic reported an error (\(label)).", identity: identity, requestID: requestID)
            }
            return error(kind: .providerRejected, message: "Anthropic reported an unknown error.", identity: identity, requestID: requestID)
        }
    }

    /// Parses the provider error type from an Anthropic error response body.
    static func providerErrorType(from body: Data) -> String? {
        guard !body.isEmpty,
              let root = try? JSONValue(parsing: body),
              case .object(let object) = root,
              case .object(let errorObject)? = object["error"],
              let raw = errorObject["type"]?.stringValue
        else {
            return nil
        }
        return safeToken(raw)
    }

    /// Parses an HTTP `Retry-After` header expressed in seconds.
    ///
    /// Unrepresentable, non-finite or negative hints are discarded instead of trapping.
    static func retryAfter(from headers: HTTPHeaders) -> Duration? {
        guard let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let seconds = Double(raw),
              seconds.isFinite,
              seconds >= 0
        else {
            return nil
        }
        let milliseconds = (seconds * 1000).rounded()
        guard let millisecondsInt = Int(exactly: milliseconds) else { return nil }
        return .milliseconds(millisecondsInt)
    }

    /// Restricts provider-supplied identifiers to a short safe token for use in messages.
    static func safeToken(_ raw: String, maxLength: Int = 64) -> String? {
        var result = ""
        for scalar in raw.unicodeScalars.prefix(maxLength) {
            let value = scalar.value
            let allowed = (value >= 48 && value <= 57)
                || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122)
                || value == 95
                || value == 45
            if allowed {
                result.unicodeScalars.append(scalar)
            }
        }
        return result.isEmpty ? nil : result
    }
}
