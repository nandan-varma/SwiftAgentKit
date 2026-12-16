import Foundation
import SwiftAgentKit

/// An embedding model handle backed by the OpenAI Embeddings API or an OpenAI-compatible server.
///
/// Create handles with ``OpenAIProvider/embedding(_:dimensions:batchLimit:)`` or
/// ``OpenAICompatibleProvider/embedding(_:dimensions:batchLimit:)``. Each call validates
/// cardinality, indexes, ordering, non-empty vectors, finite values and consistent dimensions
/// before returning vectors in input order.
public struct OpenAIEmbeddingModel: EmbeddingModel, Sendable {
    /// Default maximum number of input values per request.
    public static let defaultBatchLimit = 2048

    /// Stable provider and model identity.
    public let identity: ModelIdentity
    /// Maximum number of values accepted in one ``embed(_:)`` call.
    public let batchLimit: Int

    private let client: OpenAIClient
    private let modelID: String
    private let dimensions: Int?

    init(client: OpenAIClient, modelID: String, dimensions: Int?, batchLimit: Int) {
        self.client = client
        self.modelID = modelID
        self.dimensions = dimensions
        self.batchLimit = batchLimit
        self.identity = ModelIdentity(providerID: client.providerID, modelID: modelID)
    }

    static func validateParameters(
        modelID: String,
        dimensions: Int?,
        batchLimit: Int,
        providerID: String
    ) throws {
        guard !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIError(kind: .configuration, message: "Embedding model identifier must not be empty.", providerID: providerID)
        }
        guard batchLimit > 0 else {
            throw AIError(kind: .configuration, message: "Embedding batchLimit must be greater than zero.", providerID: providerID, modelID: modelID)
        }
        if let dimensions {
            guard dimensions > 0 else {
                throw AIError(kind: .configuration, message: "Embedding dimensions must be greater than zero.", providerID: providerID, modelID: modelID)
            }
        }
    }

    /// Embeds values in input order with one buffered Embeddings request.
    ///
    /// - Parameter values: Input strings. Must not exceed ``batchLimit``.
    /// - Returns: A batch with one vector per value in input order, plus optional usage and
    ///   the reported model identifier.
    /// - Throws: ``AIError`` or ``CancellationError``.
    public func embed(_ values: [String]) async throws -> EmbeddingBatch {
        let context = OpenAIProtocolContext(providerID: identity.providerID, modelID: modelID)
        try client.validateConfiguration(modelID: modelID)
        try Self.validateParameters(
            modelID: modelID,
            dimensions: dimensions,
            batchLimit: batchLimit,
            providerID: identity.providerID
        )
        if values.isEmpty {
            return EmbeddingBatch(embeddings: [], usage: nil, modelID: modelID)
        }
        guard values.count <= batchLimit else {
            throw context.configuration("Embedding request contains \(values.count) values, which exceeds batchLimit \(batchLimit).")
        }
        var body: [String: JSONValue] = [
            "model": .string(modelID),
            "input": .array(values.map { .string($0) }),
        ]
        if let dimensions {
            body["dimensions"] = .number(Double(dimensions))
        }
        let response = try await client.send(endpoint: .embeddings, body: .object(body), modelID: modelID)
        let requestID = safeOpenAIRequestID(response.headers["x-request-id"])
        let responseContext = context.withRequestID(requestID)
        let rootValue = try parseOpenAIJSON(response.body, context: responseContext, description: "embeddings response")
        let root = try responseContext.requiredObject(rootValue, path: "", "Embeddings response")
        guard let dataValue = root["data"], !isJSONNull(dataValue) else {
            throw responseContext.malformed("\(responseContext.displayName) embeddings response is missing its data array.", path: "/data")
        }
        let data = try responseContext.requiredArray(dataValue, path: "/data", "Embeddings data")
        guard data.count == values.count else {
            throw responseContext.malformed("\(responseContext.displayName) embeddings response returned \(data.count) vectors for \(values.count) input values.", path: "/data")
        }

        var ordered = [[Float]?](repeating: nil, count: values.count)
        var expectedDimension: Int?
        for (position, entryValue) in data.enumerated() {
            let entryPath = "/data/\(position)"
            let entry = try responseContext.requiredObject(entryValue, path: entryPath, "Embedding entry")
            let index = try responseContext.requiredInt(entry, "index", path: entryPath)
            guard index >= 0, index < values.count else {
                throw responseContext.malformed("\(responseContext.displayName) embeddings response contained an out-of-range index.", path: entryPath + "/index")
            }
            guard ordered[index] == nil else {
                throw responseContext.malformed("\(responseContext.displayName) embeddings response contained a duplicate index.", path: entryPath + "/index")
            }
            guard let embeddingValue = entry["embedding"], !isJSONNull(embeddingValue) else {
                throw responseContext.malformed("\(responseContext.displayName) embeddings response is missing an embedding vector.", path: entryPath + "/embedding")
            }
            let rawVector = try responseContext.requiredArray(embeddingValue, path: entryPath + "/embedding", "Embedding vector")
            guard !rawVector.isEmpty else {
                throw responseContext.malformed("\(responseContext.displayName) embeddings response contained an empty vector.", path: entryPath + "/embedding")
            }
            var vector: [Float] = []
            vector.reserveCapacity(rawVector.count)
            for (componentIndex, component) in rawVector.enumerated() {
                guard case .number(let number) = component, number.isFinite else {
                    throw responseContext.malformed("\(responseContext.displayName) embeddings response contained a non-numeric vector component.", path: entryPath + "/embedding/\(componentIndex)")
                }
                let floatValue = Float(number)
                guard floatValue.isFinite else {
                    throw responseContext.malformed("\(responseContext.displayName) embeddings response contained a non-finite vector component.", path: entryPath + "/embedding/\(componentIndex)")
                }
                vector.append(floatValue)
            }
            if let expectedDimension {
                guard vector.count == expectedDimension else {
                    throw responseContext.malformed("\(responseContext.displayName) embeddings response returned inconsistent vector dimensions.", path: entryPath + "/embedding")
                }
            } else {
                expectedDimension = vector.count
            }
            ordered[index] = vector
        }

        var embeddings: [[Float]] = []
        embeddings.reserveCapacity(values.count)
        for (index, vector) in ordered.enumerated() {
            guard let vector else {
                throw responseContext.malformed("\(responseContext.displayName) embeddings response did not include an embedding for input \(index).", path: "/data")
            }
            embeddings.append(vector)
        }

        let usage: TokenUsage?
        if let usageObject = try responseContext.optionalObject(root, "usage", path: "") {
            let inputTokens = try responseContext.optionalInt(usageObject, "prompt_tokens", path: "/usage")
            let totalTokens = try responseContext.optionalInt(usageObject, "total_tokens", path: "/usage")
            usage = TokenUsage(inputTokens: inputTokens, totalTokens: totalTokens)
        } else {
            usage = nil
        }
        let reportedModel = try responseContext.optionalString(root, "model", path: "")
        let resolvedModel = (reportedModel?.isEmpty == false ? reportedModel : nil) ?? modelID
        return EmbeddingBatch(embeddings: embeddings, usage: usage, modelID: resolvedModel)
    }
}

extension OpenAIEmbeddingModel: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A description that omits credentials.
    public var description: String {
        "OpenAIEmbeddingModel(providerID: \(identity.providerID), modelID: \(identity.modelID))"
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
