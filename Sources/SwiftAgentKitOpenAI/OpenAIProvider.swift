import Foundation
import SwiftAgentKit

/// A client for the OpenAI API using the Responses, Chat Completions and Embeddings endpoints.
///
/// Create model handles from the provider and pass them to `generateText`, `streamText`,
/// `ToolLoopAgent` or `embedMany`:
///
/// ```swift
/// let openAI = OpenAIProvider(apiKey: serverAPIKey)
/// let answer = try await generateText(model: openAI.responses("gpt-4.1"), prompt: "Hello")
/// ```
///
/// Keys belong on a trusted server or backend, never inside a distributed app.
public struct OpenAIProvider: Sendable {
    static let openAIProviderID = "openai"

    /// The default OpenAI API base URL.
    public static var defaultBaseURL: URL {
        guard let url = URL(string: "https://api.openai.com/v1") else {
            preconditionFailure("The default OpenAI base URL is invalid.")
        }
        return url
    }

    private let client: OpenAIClient

    /// Creates a provider configured for the OpenAI API.
    ///
    /// - Parameters:
    ///   - apiKey: OpenAI API key. Empty keys fail with a configuration error when a model is invoked.
    ///   - organization: Optional `OpenAI-Organization` header value.
    ///   - project: Optional `OpenAI-Project` header value.
    ///   - baseURL: API base URL including any prefix such as `/v1`. Defaults to ``defaultBaseURL``.
    ///   - streamLimits: Per-step streamed accumulation bounds. Defaults to `.default`.
    ///   - transport: HTTP transport used for model and embedding requests.
    public init(
        apiKey: String,
        organization: String? = nil,
        project: String? = nil,
        baseURL: URL = OpenAIProvider.defaultBaseURL,
        streamLimits: StreamLimits = .default,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) {
        self.client = OpenAIClient(
            baseURL: baseURL,
            apiKey: apiKey,
            organization: organization,
            project: project,
            customHeaders: HTTPHeaders(),
            streamLimits: streamLimits,
            transport: transport,
            providerID: Self.openAIProviderID,
            requiresAPIKey: true,
            allowsCleartextHTTP: false
        )
    }

    /// Creates a model handle backed by the OpenAI Responses API, the default OpenAI handle.
    ///
    /// - Parameters:
    ///   - modelID: Model identifier such as `gpt-4.1`.
    ///   - options: Responses API options. Requests send `store: false` by default.
    /// - Returns: A streaming, tool-capable, structured-output language model handle.
    public func responses(
        _ modelID: String,
        options: OpenAIResponsesOptions = OpenAIResponsesOptions()
    ) -> OpenAIResponsesModel {
        OpenAIResponsesModel(client: client, modelID: modelID, options: options)
    }

    /// Creates a model handle backed by the OpenAI Chat Completions API.
    ///
    /// - Parameters:
    ///   - modelID: Model identifier.
    ///   - options: Chat capability and wire options. Defaults to streaming, tools, structured
    ///     output, streamed usage and strict schemas enabled.
    /// - Returns: A language model handle.
    public func chat(
        _ modelID: String,
        options: OpenAIChatOptions = OpenAIChatOptions()
    ) -> OpenAIChatModel {
        OpenAIChatModel(
            client: client,
            modelID: modelID,
            options: options,
            capabilities: options.modelCapabilities
        )
    }

    /// Creates an embedding model handle backed by the OpenAI Embeddings API.
    ///
    /// - Parameters:
    ///   - modelID: Embedding model identifier such as `text-embedding-3-small`.
    ///   - dimensions: Optional output dimensions for models that support dimension reduction.
    ///   - batchLimit: Maximum values per request. Defaults to 2048.
    /// - Returns: An embedding model handle.
    public func embedding(
        _ modelID: String,
        dimensions: Int? = nil,
        batchLimit: Int = OpenAIEmbeddingModel.defaultBatchLimit
    ) -> OpenAIEmbeddingModel {
        OpenAIEmbeddingModel(
            client: client,
            modelID: modelID,
            dimensions: dimensions,
            batchLimit: batchLimit
        )
    }
}

/// Options for the OpenAI Responses API adapter.
public struct OpenAIResponsesOptions: Sendable, Hashable {
    /// Whether OpenAI should store the response server-side. Defaults to `false`.
    public var store: Bool
    /// Whether to request `reasoning.encrypted_content` so reasoning items can be replayed
    /// statelessly with tool calls. Defaults to `true`.
    public var includeEncryptedReasoning: Bool

    /// Creates Responses API options.
    ///
    /// - Parameters:
    ///   - store: Whether to set `store` to `true` on the wire. Defaults to `false`.
    ///   - includeEncryptedReasoning: Whether to request encrypted reasoning content for
    ///     stateless replay. Defaults to `true`.
    public init(store: Bool = false, includeEncryptedReasoning: Bool = true) {
        self.store = store
        self.includeEncryptedReasoning = includeEncryptedReasoning
    }
}

/// Capability and wire options for the Chat Completions mapper.
///
/// The same options drive ``OpenAIProvider/chat(_:options:)`` and the custom-base-URL
/// OpenAI-compatible client. Capabilities are checked before transport by the core runner and
/// by the model handle itself.
public struct OpenAIChatOptions: Sendable, Hashable {
    /// Whether the handle supports streaming responses. Defaults to `true`.
    public var streaming: Bool
    /// Whether the handle supports tool descriptors and tool call responses. Defaults to `true`.
    public var tools: Bool
    /// Whether the handle supports native JSON-schema structured output. Defaults to `true`.
    public var structuredOutput: Bool
    /// Whether to request token usage in the final streaming chunk with
    /// `stream_options.include_usage`. Defaults to `true`.
    public var streamedUsage: Bool
    /// Whether the server supports OpenAI strict schema mode: all object properties required,
    /// `additionalProperties: false`, `strict: true` and a plain object root for structured
    /// output. Defaults to `true`.
    public var strictSchemas: Bool

    /// Creates Chat Completions options.
    ///
    /// - Parameters:
    ///   - streaming: Whether streaming is supported. Defaults to `true`.
    ///   - tools: Whether tools are supported. Defaults to `true`.
    ///   - structuredOutput: Whether native structured output is supported. Defaults to `true`.
    ///   - streamedUsage: Whether to request streamed usage. Defaults to `true`.
    ///   - strictSchemas: Whether to lower schemas to OpenAI strict mode and send
    ///     `strict: true`. Defaults to `true`.
    public init(
        streaming: Bool = true,
        tools: Bool = true,
        structuredOutput: Bool = true,
        streamedUsage: Bool = true,
        strictSchemas: Bool = true
    ) {
        self.streaming = streaming
        self.tools = tools
        self.structuredOutput = structuredOutput
        self.streamedUsage = streamedUsage
        self.strictSchemas = strictSchemas
    }

    /// The model capability set derived from these options.
    public var modelCapabilities: ModelCapabilities {
        ModelCapabilities(streaming: streaming, tools: tools, structuredOutput: structuredOutput)
    }
}

/// Explicit capability opt-ins for an OpenAI-compatible server.
///
/// Compatibility defaults to streaming text only. Tools, structured output, streamed usage and
/// embeddings must be enabled when the server supports them.
public struct OpenAICompatibleCapabilities: Sendable, Hashable {
    /// Whether chat handles support tools. Defaults to `false`.
    public var tools: Bool
    /// Whether chat handles support native JSON-schema structured output. Defaults to `false`.
    public var structuredOutput: Bool
    /// Whether streaming requests should ask for usage with `stream_options.include_usage`.
    /// Defaults to `false`.
    public var streamedUsage: Bool
    /// Whether the provider allows creating embedding handles. Defaults to `false`.
    public var embeddings: Bool
    /// Whether the server supports OpenAI strict schema mode. Defaults to `false`, because many
    /// local servers accept plain JSON Schema but reject `strict: true`.
    public var strictSchemas: Bool

    /// Creates OpenAI-compatible capability opt-ins.
    ///
    /// - Parameters:
    ///   - tools: Whether tools are supported. Defaults to `false`.
    ///   - structuredOutput: Whether native structured output is supported. Defaults to `false`.
    ///   - streamedUsage: Whether streamed usage is supported. Defaults to `false`.
    ///   - embeddings: Whether embeddings are supported. Defaults to `false`.
    ///   - strictSchemas: Whether OpenAI strict schema mode is supported. Defaults to `false`.
    public init(
        tools: Bool = false,
        structuredOutput: Bool = false,
        streamedUsage: Bool = false,
        embeddings: Bool = false,
        strictSchemas: Bool = false
    ) {
        self.tools = tools
        self.structuredOutput = structuredOutput
        self.streamedUsage = streamedUsage
        self.embeddings = embeddings
        self.strictSchemas = strictSchemas
    }

    var chatOptions: OpenAIChatOptions {
        OpenAIChatOptions(
            streaming: true,
            tools: tools,
            structuredOutput: structuredOutput,
            streamedUsage: streamedUsage,
            strictSchemas: strictSchemas
        )
    }
}

/// A client for OpenAI-compatible Chat Completions and Embeddings servers such as Ollama or
/// LM Studio, or any custom base URL.
///
/// The supplied base URL keeps its path prefix such as `/v1` and each endpoint is appended once.
/// HTTPS is required except for loopback hosts; non-loopback cleartext HTTP requires the explicit
/// `allowsCleartextHTTP` opt-in. An API key is optional for local servers.
///
/// ```swift
/// if let baseURL = URL(string: "http://127.0.0.1:11434/v1") {
///     let local = try OpenAICompatibleProvider(baseURL: baseURL).chat("llama3.2")
/// }
/// ```
public struct OpenAICompatibleProvider: Sendable {
    static let compatibleProviderID = "openai-compatible"

    private let client: OpenAIClient
    private let capabilities: OpenAICompatibleCapabilities

    /// Creates an OpenAI-compatible provider.
    ///
    /// - Parameters:
    ///   - baseURL: API base URL including any prefix such as `/v1`.
    ///   - apiKey: Optional bearer token. When `nil`, no `Authorization` header is sent.
    ///   - capabilities: Explicit server capability opt-ins. Defaults to streaming text only.
    ///   - headers: Additional headers sent with every request, such as proxy headers.
    ///   - allowsCleartextHTTP: Whether non-loopback `http` URLs are trusted. Defaults to `false`.
    ///   - streamLimits: Per-step streamed accumulation bounds. Defaults to `.default`.
    ///   - transport: HTTP transport used for requests.
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` when the base URL or
    ///   API key is invalid.
    public init(
        baseURL: URL,
        apiKey: String? = nil,
        capabilities: OpenAICompatibleCapabilities = OpenAICompatibleCapabilities(),
        headers: HTTPHeaders = HTTPHeaders(),
        allowsCleartextHTTP: Bool = false,
        streamLimits: StreamLimits = .default,
        transport: any HTTPTransport = URLSessionHTTPTransport()
    ) throws {
        _ = try OpenAIURLValidator.validateBaseURL(
            baseURL,
            allowsCleartextHTTP: allowsCleartextHTTP,
            providerID: Self.compatibleProviderID
        )
        if let apiKey {
            guard !apiKey.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw AIError(
                    kind: .configuration,
                    message: "The API key must not contain line breaks.",
                    providerID: Self.compatibleProviderID
                )
            }
            guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIError(
                    kind: .configuration,
                    message: "The API key must not be empty when provided. Omit it for servers that do not require one.",
                    providerID: Self.compatibleProviderID
                )
            }
        }
        for (name, value) in headers.dictionary {
            guard !name.isEmpty, !name.contains(where: { $0 == ":" || $0 == "\r" || $0 == "\n" }) else {
                throw AIError(
                    kind: .configuration,
                    message: "Custom header names must be non-empty and must not contain colons or line breaks.",
                    providerID: Self.compatibleProviderID
                )
            }
            guard !value.contains(where: { $0 == "\r" || $0 == "\n" }) else {
                throw AIError(
                    kind: .configuration,
                    message: "Custom header values must not contain line breaks.",
                    providerID: Self.compatibleProviderID
                )
            }
        }
        self.client = OpenAIClient(
            baseURL: baseURL,
            apiKey: apiKey,
            organization: nil,
            project: nil,
            customHeaders: headers,
            streamLimits: streamLimits,
            transport: transport,
            providerID: Self.compatibleProviderID,
            requiresAPIKey: false,
            allowsCleartextHTTP: allowsCleartextHTTP
        )
        self.capabilities = capabilities
    }

    /// Creates a chat model handle for this compatible server.
    ///
    /// - Parameters:
    ///   - modelID: Model identifier understood by the server.
    ///   - options: Optional per-model capability and wire options. When `nil`, capabilities
    ///     come from the provider's ``OpenAICompatibleCapabilities``.
    /// - Returns: A language model handle.
    public func chat(_ modelID: String, options: OpenAIChatOptions? = nil) -> OpenAIChatModel {
        let resolved = options ?? capabilities.chatOptions
        return OpenAIChatModel(
            client: client,
            modelID: modelID,
            options: resolved,
            capabilities: resolved.modelCapabilities
        )
    }

    /// Creates an embedding model handle when embeddings were enabled for this provider.
    ///
    /// - Parameters:
    ///   - modelID: Embedding model identifier understood by the server.
    ///   - dimensions: Optional output dimensions.
    ///   - batchLimit: Maximum values per request. Defaults to 2048.
    /// - Returns: An embedding model handle.
    /// - Throws: ``AIError`` with kind ``AIError/Kind/unsupportedCapability`` when embeddings are
    ///   not enabled in the provider's ``OpenAICompatibleCapabilities``, or
    ///   ``AIError/Kind/configuration`` when `batchLimit` or `dimensions` are not positive.
    public func embedding(
        _ modelID: String,
        dimensions: Int? = nil,
        batchLimit: Int = OpenAIEmbeddingModel.defaultBatchLimit
    ) throws -> OpenAIEmbeddingModel {
        guard capabilities.embeddings else {
            throw AIError(
                kind: .unsupportedCapability,
                message: "Embeddings are not enabled for this OpenAI-compatible provider. Enable embeddings in OpenAICompatibleCapabilities to opt in.",
                providerID: Self.compatibleProviderID,
                modelID: modelID
            )
        }
        try OpenAIEmbeddingModel.validateParameters(
            modelID: modelID,
            dimensions: dimensions,
            batchLimit: batchLimit,
            providerID: Self.compatibleProviderID
        )
        return OpenAIEmbeddingModel(
            client: client,
            modelID: modelID,
            dimensions: dimensions,
            batchLimit: batchLimit
        )
    }
}

extension OpenAIProvider: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials and custom headers.
    public var description: String {
        "OpenAIProvider(baseURL: \(client.baseURL.absoluteString))"
    }

    /// A debug description equal to description that omits credentials.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so reflection and dumping never expose credentials.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}

extension OpenAICompatibleProvider: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials and custom headers.
    public var description: String {
        "OpenAICompatibleProvider(baseURL: \(client.baseURL.absoluteString))"
    }

    /// A debug description equal to description that omits credentials.
    public var debugDescription: String {
        description
    }

    /// An empty mirror so reflection and dumping never expose credentials or headers.
    public var customMirror: Mirror {
        Mirror(self, children: [:], displayStyle: .struct)
    }
}
