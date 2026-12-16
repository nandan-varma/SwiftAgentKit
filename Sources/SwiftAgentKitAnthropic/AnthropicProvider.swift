import Foundation
import SwiftAgentKit

/// Configuration shared by all model handles created by one AnthropicProvider.
struct AnthropicConfiguration: Sendable {
    let apiKey: String
    let baseURL: URL
    let apiVersion: String
    let maxOutputTokens: Int
    let strictTools: Bool
    let sseLimits: SSEParsingLimits
    let streamLimits: StreamLimits
    let transport: any HTTPTransport
}

extension AnthropicConfiguration: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "AnthropicConfiguration(baseURL: \(baseURL.absoluteString))"
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

/// A configured client for the Anthropic Messages API.
///
/// Create a provider with your API key, then create model handles with `model(_:capabilities:)`:
///
/// ```swift
/// import Foundation
/// import SwiftAgentKitAnthropic
///
/// let claude = AnthropicProvider(apiKey: anthropicKey).model("claude-sonnet-4-5")
/// ```
///
/// The provider is a stateless value. Model handles share its configuration and can be used
/// concurrently. Requests map system prompts to the top-level `system` field, require a
/// `max_tokens` value, stream Anthropic Messages events, preserve signed thinking blocks in
/// continuation envelopes for replay, and request native structured output through
/// `output_config.format` with `json_schema`.
public struct AnthropicProvider: Sendable {
    /// Provider identifier stored in model identities and continuation envelopes: `"anthropic"`.
    public static let providerID = "anthropic"

    /// Default Anthropic API root: `https://api.anthropic.com`.
    public static var defaultBaseURL: URL {
        guard let url = URL(string: "https://api.anthropic.com") else {
            preconditionFailure("The default Anthropic base URL is invalid.")
        }
        return url
    }

    /// Default `anthropic-version` header value: `2023-06-01`.
    public static let defaultAPIVersion = "2023-06-01"

    /// Default maximum output token count used when a request does not specify one: `4096`.
    public static let defaultMaxOutputTokens = 4096

    let configuration: AnthropicConfiguration

    /// Creates a configured Anthropic provider.
    ///
    /// Configuration is validated before the first request so invalid values fail with a
    /// configuration `AIError` without network activity.
    ///
    /// - Parameters:
    ///   - apiKey: Anthropic API key sent in the `x-api-key` header. Must not be empty.
    ///   - baseURL: API root. Defaults to `https://api.anthropic.com`. HTTPS is required except
    ///     for loopback hosts. A trailing `/v1` path is recognized so the endpoint is appended once.
    ///   - apiVersion: Value for the `anthropic-version` header. Defaults to `2023-06-01`.
    ///   - maxOutputTokens: Default `max_tokens` value for requests that omit
    ///     `ModelRequest.maxOutputTokens`. Defaults to `4096` and must be greater than zero.
    ///   - strictTools: Whether tool schemas expressible in Anthropic's strict subset are sent
    ///     with `strict: true` and a lowered schema. Tool schemas that cannot be expressed
    ///     strictly, or that exceed Anthropic's strict-schema limits, are sent as advisory
    ///     non-strict schemas and still rely on the SDK's local validation. Defaults to `true`.
    ///   - sseLimits: Bounds applied while parsing Server-Sent Events. Defaults to `.default`.
    ///   - streamLimits: Per-step streamed accumulation bounds. Defaults to `.default`.
    ///   - transport: Injectable HTTP transport. Defaults to `URLSessionHTTPTransport`.
    public init(
        apiKey: String,
        baseURL: URL = AnthropicProvider.defaultBaseURL,
        apiVersion: String = AnthropicProvider.defaultAPIVersion,
        maxOutputTokens: Int = AnthropicProvider.defaultMaxOutputTokens,
        strictTools: Bool = true,
        sseLimits: SSEParsingLimits = .default,
        streamLimits: StreamLimits = .default,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.configuration = AnthropicConfiguration(
            apiKey: apiKey,
            baseURL: baseURL,
            apiVersion: apiVersion,
            maxOutputTokens: maxOutputTokens,
            strictTools: strictTools,
            sseLimits: sseLimits,
            streamLimits: streamLimits,
            transport: transport
        )
    }

    /// Creates a model handle for an Anthropic model identifier.
    ///
    /// - Parameters:
    ///   - modelID: Anthropic model identifier, for example `claude-sonnet-4-5`.
    ///   - capabilities: Features the model supports. Defaults to streaming, tools and native
    ///     structured output enabled. Pass a narrower set for models without strict tool use
    ///     or structured output.
    /// - Returns: A stateless `AnthropicLanguageModel` handle.
    public func model(
        _ modelID: String,
        capabilities: ModelCapabilities = ModelCapabilities(streaming: true, tools: true, structuredOutput: true)
    ) -> AnthropicLanguageModel {
        AnthropicLanguageModel(
            configuration: configuration,
            identity: ModelIdentity(providerID: Self.providerID, modelID: modelID),
            capabilities: capabilities
        )
    }
}

extension AnthropicProvider: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits the API key.
    public var description: String {
        "AnthropicProvider(baseURL: \(configuration.baseURL.absoluteString))"
    }

    /// A debug description equal to description that omits the API key.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so reflection and dumping never expose the API key.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

/// A stateless Anthropic model handle conforming to `LanguageModel`.
///
/// Handles are created by `AnthropicProvider/model(_:capabilities:)`. They never store
/// conversation state; every request carries its own messages and optional continuation.
public struct AnthropicLanguageModel: LanguageModel, Sendable {
    let configuration: AnthropicConfiguration
    /// Stable provider and model identity: provider `anthropic` plus the requested model ID.
    public let identity: ModelIdentity
    /// Features advertised for this handle. Requests are checked against these before transport.
    public let capabilities: ModelCapabilities

    init(configuration: AnthropicConfiguration, identity: ModelIdentity, capabilities: ModelCapabilities) {
        self.configuration = configuration
        self.identity = identity
        self.capabilities = capabilities
    }

    /// Generates one complete model step with a non-streaming Messages request.
    ///
    /// - Parameter request: The validated portable model request.
    /// - Returns: Ordered text and tool-call parts, finish reason, usage and any thinking-block
    ///   continuation for same-model replay.
    /// - Throws: An `AIError` or `CancellationError`.
    public func generate(_ request: ModelRequest) async throws -> ModelStep {
        do {
            let encoder = AnthropicRequestEncoder(configuration: configuration, identity: identity, capabilities: capabilities)
            let httpRequest = try encoder.makeHTTPRequest(for: request, stream: false)
            if Task.isCancelled {
                throw CancellationError()
            }
            let response: HTTPResponse
            do {
                response = try await configuration.transport.send(httpRequest)
            } catch {
                throw AnthropicErrors.context(error, identity: identity)
            }
            let requestID = response.headers["request-id"]
            guard (200..<300).contains(response.statusCode) else {
                throw AnthropicErrors.httpStatus(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.body,
                    identity: identity
                )
            }
            return try AnthropicResponseDecoder.decode(data: response.body, modelID: identity.modelID, requestID: requestID)
        } catch {
            throw AnthropicErrors.context(error, identity: identity)
        }
    }

    /// Streams one model step as normalized incremental events and a terminal step.
    ///
    /// The returned sequence is cold and single-consumer. It maps Anthropic
    /// `message_start`, indexed `content_block_*` events (including `input_json_delta`),
    /// cumulative `message_delta` usage, `message_stop`, `ping` and in-stream errors.
    /// Thinking deltas are accumulated for continuation replay without emitting portable events.
    ///
    /// - Parameter request: The validated portable model request.
    /// - Returns: A `ModelStepStream` ending with exactly one `finish` event on success.
    public func stream(_ request: ModelRequest) -> ModelStepStream {
        let configuration = configuration
        let identity = identity
        let capabilities = capabilities
        return ModelStepStream { continuation in
            let task = Task {
                var requestID: String?
                do {
                    let encoder = AnthropicRequestEncoder(configuration: configuration, identity: identity, capabilities: capabilities)
                    let httpRequest = try encoder.makeHTTPRequest(for: request, stream: true)
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    let response: HTTPStreamResponse
                    do {
                        response = try await configuration.transport.stream(httpRequest)
                    } catch {
                        throw AnthropicErrors.context(error, identity: identity)
                    }
                    requestID = response.headers["request-id"]
                    guard (200..<300).contains(response.statusCode) else {
                        var bodyData = Data()
                        do {
                            bodyData = try await response.body.collect(maxBytes: 65_536)
                        } catch let error as CancellationError {
                            throw error
                        } catch {
                            bodyData = Data()
                        }
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        throw AnthropicErrors.httpStatus(
                            statusCode: response.statusCode,
                            headers: response.headers,
                            body: bodyData,
                            identity: identity
                        )
                    }
                    let eventStream = response.body.sseEvents(idleTimeout: request.idleTimeout, limits: configuration.sseLimits)
                    var iterator = eventStream.makeAsyncIterator()
                    var decoder = AnthropicStreamDecoder(modelID: identity.modelID, requestID: requestID, streamLimits: configuration.streamLimits)
                    while true {
                        let event = try await iterator.next()
                        guard let event else {
                            if Task.isCancelled {
                                throw CancellationError()
                            }
                            throw AnthropicErrors.protocolError(
                                "Anthropic stream ended before message_stop.",
                                identity: identity,
                                requestID: requestID
                            )
                        }
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        let outputs = try decoder.consume(event)
                        for output in outputs {
                            switch continuation.yield(output) {
                            case .enqueued:
                                break
                            case .dropped:
                                throw AnthropicErrors.error(
                                    kind: .streamCapacity,
                                    message: "The model stream event buffer overflowed.",
                                    identity: identity,
                                    requestID: requestID
                                )
                            case .terminated:
                                return
                            @unknown default:
                                return
                            }
                        }
                        if decoder.isFinished {
                            continuation.finish()
                            return
                        }
                    }
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: AnthropicErrors.context(error, identity: identity, requestID: requestID))
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

extension AnthropicLanguageModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials and request payloads.
    public var description: String {
        "AnthropicLanguageModel(providerID: \(identity.providerID), modelID: \(identity.modelID))"
    }

    /// A debug description equal to description.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so reflection and dumping never expose credentials.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}
