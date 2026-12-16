import Foundation

/// Embeds a single value using an ``EmbeddingModel``.
///
/// - Parameters:
///   - model: Embedding model handle.
///   - value: Text to embed.
/// - Returns: One validated embedding vector with optional usage and model metadata.
/// - Throws: ``AIError`` or ``CancellationError``.
public func embed(model: any EmbeddingModel, value: String) async throws -> EmbeddingResult {
    let batch = try await embedMany(model: model, values: [value])
    guard let embedding = batch.embeddings.first else {
        throw AIError(
            kind: .malformedProtocol,
            message: "Embedding model returned no vectors for one input value.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    return EmbeddingResult(embedding: embedding, usage: batch.usage, modelID: batch.modelID)
}

/// Embeds values in order, splitting requests at the model's ``EmbeddingModel/batchLimit``.
///
/// Each batch is checked for ordering, cardinality, finite values and consistent non-empty
/// dimensions before returning. Any failure throws and no partial result is returned.
///
/// - Parameters:
///   - model: Embedding model handle.
///   - values: Text values to embed in order.
/// - Returns: All embedding vectors in input order.
/// - Throws: ``AIError`` or ``CancellationError``.
public func embedMany(model: any EmbeddingModel, values: [String]) async throws -> EmbeddingBatch {
    guard model.batchLimit > 0 else {
        throw AIError(
            kind: .configuration,
            message: "EmbeddingModel.batchLimit must be greater than zero.",
            providerID: model.identity.providerID,
            modelID: model.identity.modelID
        )
    }
    if values.isEmpty {
        return EmbeddingBatch(embeddings: [], usage: nil, modelID: model.identity.modelID)
    }

    var allEmbeddings: [[Float]] = []
    allEmbeddings.reserveCapacity(values.count)
    var usages: [TokenUsage] = []
    var allUsagesReported = true
    var reportedModelID: String?

    var start = 0
    while start < values.count {
        try Task.checkCancellation()
        let end = min(start + model.batchLimit, values.count)
        let chunk = Array(values[start..<end])
        let batch: EmbeddingBatch
        do {
            batch = try await model.embed(chunk)
        } catch let error as AIError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw AIError(
                kind: .transport,
                message: "Embedding model invocation failed.",
                providerID: model.identity.providerID,
                modelID: model.identity.modelID
            )
        }
        guard batch.embeddings.count == chunk.count else {
            throw AIError(
                kind: .malformedProtocol,
                message: "Embedding model returned \(batch.embeddings.count) vectors for \(chunk.count) input values.",
                providerID: model.identity.providerID,
                modelID: model.identity.modelID
            )
        }
        for vector in batch.embeddings {
            guard !vector.isEmpty else {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Embedding model returned an empty vector.",
                    providerID: model.identity.providerID,
                    modelID: model.identity.modelID
                )
            }
            guard vector.allSatisfy(\.isFinite) else {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Embedding model returned a non-finite value.",
                    providerID: model.identity.providerID,
                    modelID: model.identity.modelID
                )
            }
            if let dimension = allEmbeddings.first?.count, vector.count != dimension {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Embedding model returned inconsistent vector dimensions.",
                    providerID: model.identity.providerID,
                    modelID: model.identity.modelID
                )
            }
            allEmbeddings.append(vector)
        }
        if let usage = batch.usage {
            usages.append(usage)
        } else {
            allUsagesReported = false
        }
        if let modelID = batch.modelID {
            if let reportedModelID, reportedModelID != modelID {
                throw AIError(
                    kind: .malformedProtocol,
                    message: "Embedding batches reported conflicting model identifiers.",
                    providerID: model.identity.providerID,
                    modelID: model.identity.modelID
                )
            }
            reportedModelID = modelID
        }
        start = end
    }

    let usage: TokenUsage? = (allUsagesReported && usages.count == ((values.count + model.batchLimit - 1) / model.batchLimit)) ? TokenUsage.sum(usages) : nil
    return EmbeddingBatch(embeddings: allEmbeddings, usage: usage, modelID: reportedModelID ?? model.identity.modelID)
}