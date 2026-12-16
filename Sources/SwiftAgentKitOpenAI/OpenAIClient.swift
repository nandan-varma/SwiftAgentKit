import Foundation
import SwiftAgentKit

/// The OpenAI REST endpoints used by this module.
enum OpenAIEndpoint: String, Sendable {
    case responses = "/responses"
    case chatCompletions = "/chat/completions"
    case embeddings = "/embeddings"

    static let allEndpointSuffixes: [String] = [
        OpenAIEndpoint.responses.rawValue,
        OpenAIEndpoint.chatCompletions.rawValue,
        OpenAIEndpoint.embeddings.rawValue,
    ]
}

/// Context attached to provider protocol errors.
struct OpenAIProtocolContext: Sendable {
    let providerID: String
    let modelID: String
    let requestID: String?
    let displayName: String

    init(providerID: String, modelID: String, requestID: String? = nil) {
        self.providerID = providerID
        self.modelID = modelID
        self.requestID = requestID
        self.displayName = providerID == OpenAIProvider.openAIProviderID ? "OpenAI" : "The provider"
    }

    func withRequestID(_ requestID: String?) -> OpenAIProtocolContext {
        OpenAIProtocolContext(providerID: providerID, modelID: modelID, requestID: self.requestID ?? requestID)
    }

    func malformed(_ message: String, path: String? = nil) -> AIError {
        AIError(
            kind: .malformedProtocol,
            message: message,
            providerID: providerID,
            modelID: modelID,
            requestID: requestID,
            path: path
        )
    }

    func rejected(_ message: String, path: String? = nil) -> AIError {
        AIError(
            kind: .providerRejected,
            message: message,
            providerID: providerID,
            modelID: modelID,
            requestID: requestID,
            path: path
        )
    }

    func configuration(_ message: String, path: String? = nil) -> AIError {
        AIError(
            kind: .configuration,
            message: message,
            providerID: providerID,
            modelID: modelID,
            path: path
        )
    }

    func unsupported(_ message: String, path: String? = nil) -> AIError {
        AIError(
            kind: .unsupportedCapability,
            message: message,
            providerID: providerID,
            modelID: modelID,
            path: path
        )
    }

    /// Maps a provider error code reported inside a successful HTTP response or stream.
    func streamError(code rawCode: String?, type rawType: String?, status: Int?) -> AIError {
        let code = safeOpenAIIdentifier(rawCode)
        let type = safeOpenAIIdentifier(rawType)
        var parts: [String] = []
        if let code {
            parts.append("code: \(code)")
        } else if let type {
            parts.append("type: \(type)")
        }
        let detail = parts.isEmpty ? "" : ", \(parts.joined(separator: ", "))"
        if code == "insufficient_quota" || type == "insufficient_quota" {
            return AIError(
                kind: .providerQuota,
                message: "\(displayName) quota exceeded\(detail).",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID
            )
        }
        if code == "rate_limit_exceeded" || type == "rate_limit_error" || status == 429 {
            return AIError(
                kind: .providerStatus(429),
                message: "\(displayName) rate limit exceeded\(detail).",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID
            )
        }
        if status == 401 || status == 403 || code == "invalid_api_key" || type == "authentication_error" || type == "permission_error" {
            return AIError(
                kind: .providerAuthentication,
                message: "\(displayName) rejected the API key\(detail).",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID
            )
        }
        return AIError(
            kind: .providerRejected,
            message: "\(displayName) reported an error\(detail).",
            providerID: providerID,
            modelID: modelID,
            requestID: requestID
        )
    }
}

/// Shared HTTP client for OpenAI and OpenAI-compatible endpoints.
struct OpenAIClient: Sendable {
    let baseURL: URL
    let apiKey: String?
    let organization: String?
    let project: String?
    let customHeaders: HTTPHeaders
    let streamLimits: StreamLimits
    let transport: any HTTPTransport
    let providerID: String
    let requiresAPIKey: Bool
    let allowsCleartextHTTP: Bool

    var displayName: String {
        providerID == OpenAIProvider.openAIProviderID ? "OpenAI" : "The provider"
    }

    /// Validates credentials and URL configuration before any network call.
    func validateConfiguration(modelID: String? = nil) throws {
        try streamLimits.validate(providerID: providerID, modelID: modelID)
        if requiresAPIKey {
            guard let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIError(
                    kind: .configuration,
                    message: "OpenAI API key must not be empty.",
                    providerID: providerID,
                    modelID: modelID
                )
            }
        }
        if let apiKey {
            if apiKey.contains(where: { $0 == "\r" || $0 == "\n" }) {
                throw AIError(
                    kind: .configuration,
                    message: "The API key must not contain line breaks.",
                    providerID: providerID,
                    modelID: modelID
                )
            }
            if apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw AIError(
                    kind: .configuration,
                    message: "The API key must not be empty when provided. Omit it for servers that do not require one.",
                    providerID: providerID,
                    modelID: modelID
                )
            }
        }
        for (name, value) in customHeaders.dictionary where value.contains(where: { $0 == "\r" || $0 == "\n" }) {
            throw AIError(
                kind: .configuration,
                message: "The '\(name)' header must not contain line breaks.",
                providerID: providerID,
                modelID: modelID
            )
        }
        for (name, value) in [("organization", organization), ("project", project)] {
            if let value, value.contains(where: { $0 == "\r" || $0 == "\n" }) {
                throw AIError(
                    kind: .configuration,
                    message: "The \(name) value must not contain line breaks.",
                    providerID: providerID,
                    modelID: modelID
                )
            }
        }
        _ = try resolveURL(for: .chatCompletions)
    }

    /// Resolves an endpoint URL from the configured base URL.
    func resolveURL(for endpoint: OpenAIEndpoint) throws -> URL {
        try OpenAIURLValidator.resolveEndpoint(
            baseURL: baseURL,
            endpoint: endpoint,
            allowsCleartextHTTP: allowsCleartextHTTP,
            providerID: providerID
        )
    }

    /// Builds a JSON POST request with authentication and content headers.
    func makeRequest(
        endpoint: OpenAIEndpoint,
        body: JSONValue,
        stream: Bool,
        modelID: String
    ) throws -> HTTPRequest {
        try validateConfiguration(modelID: modelID)
        guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIError(
                kind: .configuration,
                message: "Model identifier must not be empty.",
                providerID: providerID
            )
        }
        let url = try resolveURL(for: endpoint)
        let bodyData: Data
        do {
            bodyData = try body.encodedData(sortedKeys: true)
        } catch let error as AIError {
            if case .invalidJSON = error.kind {
                throw AIError(
                    kind: .configuration,
                    message: "The request could not be encoded as JSON because it contains a non-finite or out-of-range number.",
                    providerID: providerID,
                    modelID: modelID
                )
            }
            throw error
        }
        var headers = customHeaders
        if let apiKey {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        if let organization, !organization.isEmpty {
            headers["OpenAI-Organization"] = organization
        }
        if let project, !project.isEmpty {
            headers["OpenAI-Project"] = project
        }
        headers["Content-Type"] = "application/json"
        headers["Accept"] = stream ? "text/event-stream" : "application/json"
        return HTTPRequest(method: "POST", url: url, headers: headers, body: bodyData)
    }

    /// Sends a buffered request and maps non-success responses to AIError.
    func send(endpoint: OpenAIEndpoint, body: JSONValue, modelID: String) async throws -> HTTPResponse {
        let request = try makeRequest(endpoint: endpoint, body: body, stream: false, modelID: modelID)
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as AIError {
            throw Self.enriching(error, providerID: providerID, modelID: modelID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AIError(
                kind: .transport,
                message: "\(displayName) request failed before a response was received.",
                providerID: providerID,
                modelID: modelID
            )
        }
        guard (200..<300).contains(response.statusCode) else {
            throw httpError(statusCode: response.statusCode, headers: response.headers, body: response.body, modelID: modelID)
        }
        return response
    }

    /// Opens a streaming request, mapping non-success statuses to AIError.
    func openStream(
        endpoint: OpenAIEndpoint,
        body: JSONValue,
        modelID: String
    ) async throws -> (response: HTTPStreamResponse, requestID: String?) {
        let request = try makeRequest(endpoint: endpoint, body: body, stream: true, modelID: modelID)
        let response: HTTPStreamResponse
        do {
            response = try await transport.stream(request)
        } catch let error as AIError {
            throw Self.enriching(error, providerID: providerID, modelID: modelID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AIError(
                kind: .transport,
                message: "\(displayName) stream failed before response headers were received.",
                providerID: providerID,
                modelID: modelID
            )
        }
        guard (200..<300).contains(response.statusCode) else {
            var errorBody = Data()
            do {
                errorBody = try await response.body.collect()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errorBody = Data()
            }
            throw httpError(statusCode: response.statusCode, headers: response.headers, body: errorBody, modelID: modelID)
        }
        return (response, safeOpenAIRequestID(response.headers["x-request-id"]))
    }

    /// Maps a non-success HTTP response to a typed provider error.
    func httpError(statusCode: Int, headers: HTTPHeaders, body: Data, modelID: String) -> AIError {
        let requestID = safeOpenAIRequestID(headers["x-request-id"])
        let context = OpenAIProtocolContext(providerID: providerID, modelID: modelID, requestID: requestID)
        let info = parseOpenAIErrorEnvelope(body)
        let retryAfter = openAIRetryAfter(from: headers)
        let detail = Self.errorDetail(code: info?.code, type: info?.type)

        if statusCode == 401 || statusCode == 403 {
            return AIError(
                kind: .providerAuthentication,
                message: "\(context.displayName) rejected the API key (HTTP \(statusCode)\(detail)).",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID
            )
        }
        if statusCode == 429 {
            if info?.code == "insufficient_quota" || info?.type == "insufficient_quota" {
                return AIError(
                    kind: .providerQuota,
                    message: "\(context.displayName) quota exceeded (HTTP 429\(detail)).",
                    providerID: providerID,
                    modelID: modelID,
                    requestID: requestID
                )
            }
            return AIError(
                kind: .providerStatus(429),
                message: "\(context.displayName) rate limit exceeded (HTTP 429\(detail)).",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID,
                retryAfter: retryAfter
            )
        }
        return AIError(
            kind: .providerStatus(statusCode),
            message: "\(context.displayName) request failed with HTTP \(statusCode)\(detail).",
            providerID: providerID,
            modelID: modelID,
            requestID: requestID,
            retryAfter: retryAfter
        )
    }

    static func errorDetail(code: String?, type: String?) -> String {
        var parts: [String] = []
        if let code {
            parts.append("code: \(code)")
        } else if let type {
            parts.append("type: \(type)")
        }
        return parts.isEmpty ? "" : ", \(parts.joined(separator: ", "))"
    }

    static func enriching(_ error: AIError, providerID: String, modelID: String) -> AIError {
        if error.providerID != nil && error.modelID != nil {
            return error
        }
        return AIError(
            kind: error.kind,
            message: error.message,
            providerID: error.providerID ?? providerID,
            modelID: error.modelID ?? modelID,
            requestID: error.requestID,
            path: error.path,
            issues: error.issues,
            retryAfter: error.retryAfter
        )
    }
}

/// Validates base URLs and appends endpoint paths exactly once.
enum OpenAIURLValidator {
    static func validateBaseURL(
        _ baseURL: URL,
        allowsCleartextHTTP: Bool,
        providerID: String
    ) throws -> URLComponents {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw configurationError("The base URL is not a valid URL.", providerID: providerID)
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw configurationError("The base URL must use https (or http for a loopback host).", providerID: providerID)
        }
        guard let host = components.host, !host.isEmpty else {
            throw configurationError("The base URL must include a host.", providerID: providerID)
        }
        guard components.user == nil, components.password == nil else {
            throw configurationError("The base URL must not include user information.", providerID: providerID)
        }
        guard components.query == nil, components.fragment == nil else {
            throw configurationError("The base URL must not include a query or fragment.", providerID: providerID)
        }
        if scheme == "http" && !isLoopback(host: host) && !allowsCleartextHTTP {
            throw configurationError(
                "The base URL uses cleartext HTTP for a non-loopback host. Use HTTPS or enable allowsCleartextHTTP for a trusted host.",
                providerID: providerID
            )
        }
        let normalizedPath = normalizedBasePath(components.percentEncodedPath)
        for suffix in OpenAIEndpoint.allEndpointSuffixes where normalizedPath.hasSuffix(suffix) {
            throw configurationError(
                "The base URL must be the API base (for example https://api.openai.com/v1), not an endpoint URL.",
                providerID: providerID
            )
        }
        components.percentEncodedPath = normalizedPath
        components.query = nil
        components.fragment = nil
        return components
    }

    static func resolveEndpoint(
        baseURL: URL,
        endpoint: OpenAIEndpoint,
        allowsCleartextHTTP: Bool,
        providerID: String
    ) throws -> URL {
        var components = try validateBaseURL(baseURL, allowsCleartextHTTP: allowsCleartextHTTP, providerID: providerID)
        components.percentEncodedPath = components.percentEncodedPath + endpoint.rawValue
        guard let url = components.url else {
            throw configurationError("The base URL could not be combined with the API endpoint.", providerID: providerID)
        }
        return url
    }

    private static func normalizedBasePath(_ path: String) -> String {
        var result = path
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    private static func isLoopback(host: String) -> Bool {
        let lowered = host.lowercased()
        if lowered == "localhost" || lowered == "::1" || lowered == "[::1]" || lowered == "0:0:0:0:0:0:0:1" {
            return true
        }
        if lowered.hasPrefix("127.") {
            let octets = lowered.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4 else { return false }
            for octet in octets {
                guard let value = Int(octet), (0...255).contains(value) else { return false }
            }
            return true
        }
        return false
    }

    private static func configurationError(_ message: String, providerID: String) -> AIError {
        AIError(kind: .configuration, message: message, providerID: providerID)
    }
}

/// Safe provider error fields extracted from an error response body. Messages are intentionally not stored.
struct OpenAIErrorInfo: Sendable {
    let code: String?
    let type: String?
}

func parseOpenAIErrorEnvelope(_ data: Data) -> OpenAIErrorInfo? {
    guard !data.isEmpty, let root = try? JSONValue(parsing: data), let object = root.objectValue else {
        return nil
    }
    if let errorValue = object["error"] {
        guard let errorObject = errorValue.objectValue else { return nil }
        return OpenAIErrorInfo(
            code: safeOpenAIIdentifier(errorObject["code"]?.stringValue),
            type: safeOpenAIIdentifier(errorObject["type"]?.stringValue)
        )
    }
    return OpenAIErrorInfo(
        code: safeOpenAIIdentifier(object["code"]?.stringValue),
        type: safeOpenAIIdentifier(object["type"]?.stringValue)
    )
}

func safeOpenAIIdentifier(_ value: String?, maxLength: Int = 64) -> String? {
    guard let value, !value.isEmpty, value.utf8.count <= maxLength else { return nil }
    for scalar in value.unicodeScalars {
        let code = scalar.value
        let isDigit = code >= 48 && code <= 57
        let isUpper = code >= 65 && code <= 90
        let isLower = code >= 97 && code <= 122
        let isPunctuation = code == 95 || code == 45 || code == 46
        if !(isDigit || isUpper || isLower || isPunctuation) {
            return nil
        }
    }
    return value
}

func safeOpenAIRequestID(_ value: String?) -> String? {
    safeOpenAIIdentifier(value, maxLength: 128)
}

func openAIRetryAfter(from headers: HTTPHeaders) -> Duration? {
    if let rawMilliseconds = headers["retry-after-ms"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       let milliseconds = Double(rawMilliseconds), milliseconds.isFinite, milliseconds >= 0 {
        let rounded = milliseconds.rounded()
        if let wholeMilliseconds = Int64(exactly: rounded) {
            return .milliseconds(wholeMilliseconds)
        }
    }
    guard let raw = headers["retry-after"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
    }
    if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
        return openAIDuration(seconds: seconds)
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: raw) else { return nil }
    let delta = date.timeIntervalSinceNow
    guard delta.isFinite else { return nil }
    return openAIDuration(seconds: max(delta, 0))
}

private func openAIDuration(seconds: Double) -> Duration? {
    guard seconds.isFinite, seconds >= 0 else { return nil }
    if seconds == 0 { return .zero }
    let whole = seconds.rounded(.towardZero)
    let fractional = seconds - whole
    guard let wholeSeconds = Int64(exactly: whole),
          let attoseconds = Int64(exactly: (fractional * 1e18).rounded(.towardZero))
    else {
        return nil
    }
    return Duration(secondsComponent: wholeSeconds, attosecondsComponent: attoseconds)
}

extension OpenAIProtocolContext {
    func requiredObject(_ value: JSONValue, path: String, _ description: String) throws -> [String: JSONValue] {
        guard let object = value.objectValue else {
            throw malformed("\(description) must be a JSON object.", path: path.isEmpty ? nil : path)
        }
        return object
    }

    func requiredArray(_ value: JSONValue, path: String, _ description: String) throws -> [JSONValue] {
        guard let array = value.arrayValue else {
            throw malformed("\(description) must be a JSON array.", path: path.isEmpty ? nil : path)
        }
        return array
    }

    func requiredString(_ object: [String: JSONValue], _ key: String, path: String) throws -> String {
        let fieldPath = path + "/" + Schema.escapePointerToken(key)
        guard let value = object[key], !isJSONNull(value) else {
            throw malformed("\(displayName) response is missing the required '\(key)' field.", path: fieldPath)
        }
        guard case .string(let string) = value else {
            throw malformed("\(displayName) response field '\(key)' must be a string.", path: fieldPath)
        }
        return string
    }

    func optionalString(_ object: [String: JSONValue], _ key: String, path: String) throws -> String? {
        guard let value = object[key], !isJSONNull(value) else { return nil }
        guard case .string(let string) = value else {
            throw malformed("\(displayName) response field '\(key)' must be a string.", path: path + "/" + Schema.escapePointerToken(key))
        }
        return string
    }

    func requiredInt(_ object: [String: JSONValue], _ key: String, path: String) throws -> Int {
        let fieldPath = path + "/" + Schema.escapePointerToken(key)
        guard let value = object[key], !isJSONNull(value) else {
            throw malformed("\(displayName) response is missing the required '\(key)' field.", path: fieldPath)
        }
        guard let integer = value.integerValue else {
            throw malformed("\(displayName) response field '\(key)' must be an integer.", path: fieldPath)
        }
        return integer
    }

    func optionalInt(_ object: [String: JSONValue], _ key: String, path: String) throws -> Int? {
        guard let value = object[key], !isJSONNull(value) else { return nil }
        guard let integer = value.integerValue else {
            throw malformed("\(displayName) response field '\(key)' must be an integer.", path: path + "/" + Schema.escapePointerToken(key))
        }
        return integer
    }

    func optionalBool(_ object: [String: JSONValue], _ key: String, path: String) throws -> Bool? {
        guard let value = object[key], !isJSONNull(value) else { return nil }
        guard case .bool(let boolean) = value else {
            throw malformed("\(displayName) response field '\(key)' must be a boolean.", path: path + "/" + Schema.escapePointerToken(key))
        }
        return boolean
    }

    func optionalObject(_ object: [String: JSONValue], _ key: String, path: String) throws -> [String: JSONValue]? {
        guard let value = object[key], !isJSONNull(value) else { return nil }
        guard let nested = value.objectValue else {
            throw malformed("\(displayName) response field '\(key)' must be a JSON object.", path: path + "/" + Schema.escapePointerToken(key))
        }
        return nested
    }

    func optionalArray(_ object: [String: JSONValue], _ key: String, path: String) throws -> [JSONValue]? {
        guard let value = object[key], !isJSONNull(value) else { return nil }
        guard let nested = value.arrayValue else {
            throw malformed("\(displayName) response field '\(key)' must be a JSON array.", path: path + "/" + Schema.escapePointerToken(key))
        }
        return nested
    }

    /// Parses a JSON error payload delivered inside a successful HTTP stream.
    func inStreamError(from object: [String: JSONValue]) -> AIError? {
        guard let errorValue = object["error"], !isJSONNull(errorValue) else { return nil }
        let errorObject = errorValue.objectValue
        let code = errorObject?["code"]?.stringValue
        let type = errorObject?["type"]?.stringValue
        let status = errorObject?["status"]?.integerValue ?? object["status"]?.integerValue
        return streamError(code: code, type: type, status: status)
    }
}

func isJSONNull(_ value: JSONValue) -> Bool {
    if case .null = value { return true }
    return false
}

/// Parses a provider JSON response body, mapping malformed JSON to a protocol error.
func parseOpenAIJSON(_ data: Data, context: OpenAIProtocolContext, description: String, path: String? = nil) throws -> JSONValue {
    do {
        return try JSONValue(parsing: data)
    } catch let error as AIError {
        if case .invalidJSON = error.kind {
            throw context.malformed("\(context.displayName) \(description) was not valid JSON.", path: path)
        }
        throw error
    }
}

/// Validates a structured output format name for OpenAI JSON schema formats.
func validatedOpenAISchemaName(_ name: String?, context: OpenAIProtocolContext) throws -> String {
    let resolved = name ?? "output"
    let scalars = resolved.unicodeScalars
    let isValid: Bool = {
        guard !resolved.isEmpty, scalars.count <= 64 else { return false }
        for scalar in scalars {
            let code = scalar.value
            let isDigit = code >= 48 && code <= 57
            let isUpper = code >= 65 && code <= 90
            let isLower = code >= 97 && code <= 122
            let isPunctuation = code == 95 || code == 45
            if !(isDigit || isUpper || isLower || isPunctuation) {
                return false
            }
        }
        return true
    }()
    guard isValid else {
        throw context.configuration("Structured output names must contain 1 to 64 ASCII letters, digits, underscores or dashes.")
    }
    return resolved
}

/// Validates a tool name against the OpenAI function-name pattern.
func validatedOpenAIToolName(_ name: String, context: OpenAIProtocolContext) throws -> String {
    let scalars = name.unicodeScalars
    let isValid: Bool = {
        guard !name.isEmpty, scalars.count <= 64 else { return false }
        for scalar in scalars {
            let code = scalar.value
            let isDigit = code >= 48 && code <= 57
            let isUpper = code >= 65 && code <= 90
            let isLower = code >= 97 && code <= 122
            let isPunctuation = code == 95 || code == 45
            if !(isDigit || isUpper || isLower || isPunctuation) {
                return false
            }
        }
        return true
    }()
    guard isValid else {
        throw context.configuration("Tool names must contain 1 to 64 ASCII letters, digits, underscores or dashes.")
    }
    return name
}

/// Lowers a portable schema into a strict JSON Schema document accepted by OpenAI strict mode.
///
/// Strict mode requires every object property to be listed in required and sets
/// additionalProperties to false. Optional properties become required nullable values so
/// absence and explicit null remain valid while every field is present on the wire.
func lowerOpenAIStrictSchema(_ schema: Schema, context: OpenAIProtocolContext) throws -> JSONValue {
    do {
        try schema.validateSchema()
    } catch let error as AIError {
        throw OpenAIClient.enriching(error, providerID: context.providerID, modelID: context.modelID)
    }
    return lowerStrictNode(schema)
}

/// Validates a schema that OpenAI strict mode requires to have a plain object root.
func requireObjectRoot(_ schema: Schema, context: OpenAIProtocolContext, kind: AIError.Kind, message: String) throws {
    if case .object = schema.underlyingSchema {
        return
    }
    throw AIError(
        kind: kind,
        message: message,
        providerID: context.providerID,
        modelID: context.modelID,
        path: "/"
    )
}

private func lowerStrictNode(_ schema: Schema) -> JSONValue {
    switch schema {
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
            "items": lowerStrictNode(element),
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
            required.append(.string(key))
            switch property {
            case .required(let inner):
                propertySchemas[key] = lowerStrictNode(inner)
            case .optional(let inner):
                propertySchemas[key] = strictNullableNode(inner)
            }
        }
        return .object([
            "type": .string("object"),
            "properties": .object(propertySchemas),
            "required": .array(required),
            "additionalProperties": .bool(false),
        ])
    case .nullable(let inner):
        return strictNullableNode(inner)
    case .described(let description, let inner):
        return addingDescription(description, to: lowerStrictNode(inner))
    }
}

private func addingDescription(_ description: String, to schema: JSONValue) -> JSONValue {
    guard case .object(var object) = schema else {
        return schema
    }
    object["description"] = .string(description)
    return .object(object)
}

private func strictNullableNode(_ schema: Schema) -> JSONValue {
    if case .described(let description, let inner) = schema {
        return addingDescription(description, to: strictNullableNode(inner))
    }
    if case .nullable = schema {
        // Optional wrapping nullable is legal; lower the inner nullable once.
        return lowerStrictNode(schema)
    }
    return .object([
        "anyOf": .array([
            lowerStrictNode(schema),
            .object(["type": .string("null")]),
        ]),
    ])
}

/// Validates a request's sampling numbers and token limit.
func validateOpenAIRequestParameters(_ request: ModelRequest, context: OpenAIProtocolContext) throws {
    if let temperature = request.temperature {
        guard temperature.isFinite, temperature >= 0 else {
            throw context.configuration("temperature must be a finite non-negative number.")
        }
    }
    if let topP = request.topP {
        guard topP.isFinite, topP > 0, topP <= 1 else {
            throw context.configuration("topP must be a finite number greater than zero and at most one.")
        }
    }
    if let maxOutputTokens = request.maxOutputTokens {
        guard maxOutputTokens > 0 else {
            throw context.configuration("maxOutputTokens must be greater than zero.")
        }
    }
    if request.messages.isEmpty {
        throw context.configuration("ModelRequest.messages must contain at least one message.")
    }
}

/// Preflights tools, structured output and tool/structured exclusivity for direct model calls.
func validateOpenAIRequestCapabilities(
    _ request: ModelRequest,
    capabilities: ModelCapabilities,
    context: OpenAIProtocolContext
) throws {
    if request.output.isStructured && !request.tools.isEmpty {
        throw context.unsupported("Combining tools with typed structured output is not supported in v2.0.")
    }
    if request.output.isStructured && !capabilities.structuredOutput {
        throw context.unsupported("This model handle does not support native structured output.")
    }
    if !request.tools.isEmpty && !capabilities.tools {
        throw context.unsupported("This model handle does not support tools.")
    }
    var names = Set<String>()
    for descriptor in request.tools {
        guard !descriptor.name.isEmpty else {
            throw context.configuration("Tool names must not be empty.")
        }
        guard names.insert(descriptor.name).inserted else {
            throw context.configuration("Duplicate tool name '\(descriptor.name)'.")
        }
        do {
            try descriptor.schema.validateSchema()
        } catch let error as AIError {
            throw OpenAIClient.enriching(error, providerID: context.providerID, modelID: context.modelID)
        }
    }
    if let schema = request.output.schema {
        do {
            try schema.validateSchema()
        } catch let error as AIError {
            throw OpenAIClient.enriching(error, providerID: context.providerID, modelID: context.modelID)
        }
    }
}

/// Decodes a continuation envelope payload produced by the Responses adapter.
func decodeResponsesContinuationPayload(
    _ payload: JSONValue,
    context: OpenAIProtocolContext
) throws -> (anchor: Int, items: [JSONValue]) {
    guard let object = payload.objectValue,
          object["kind"]?.stringValue == "responses",
          object["version"]?.integerValue == 1,
          let anchor = object["anchor"]?.integerValue,
          anchor >= 0,
          let items = object["items"]?.arrayValue else {
        throw context.configuration("The continuation envelope is not a valid OpenAI Responses continuation.")
    }
    return (anchor, items)
}

extension OpenAIClient: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "OpenAIClient(providerID: \(providerID), baseURL: \(baseURL.absoluteString))"
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}
