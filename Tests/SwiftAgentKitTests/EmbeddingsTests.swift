import Foundation
import Testing
@testable import SwiftAgentKit

@Suite("Embeddings")
struct EmbeddingsTests {
    @Test func embedReturnsSingleVectorAndMetadata() async throws {
        let model = TestEmbeddingModel(batchLimit: 4) { values in
            EmbeddingBatch(
                embeddings: values.map { _ in [0.5, 0.25] },
                usage: TokenUsage(inputTokens: 2, totalTokens: 2),
                modelID: "reported-model"
            )
        }
        let result = try await embed(model: model, value: "hello")
        #expect(result.embedding == [0.5, 0.25])
        #expect(result.usage == TokenUsage(inputTokens: 2, totalTokens: 2))
        #expect(result.modelID == "reported-model")
    }

    @Test func embedManyBatchesByLimitAndPreservesOrder() async throws {
        let recorder = ChunkRecorder()
        let model = TestEmbeddingModel(batchLimit: 2) { values in
            recorder.record(values)
            let vectors = values.map { value -> [Float] in
                let scalar = Float(value.count)
                return [scalar, scalar * 2]
            }
            return EmbeddingBatch(
                embeddings: vectors,
                usage: TokenUsage(inputTokens: values.count, outputTokens: 0),
                modelID: "embed-1"
            )
        }
        let result = try await embedMany(model: model, values: ["a", "bb", "ccc", "dddd", "eeeee"])
        #expect(recorder.chunks == [["a", "bb"], ["ccc", "dddd"], ["eeeee"]])
        #expect(result.embeddings == [[1, 2], [2, 4], [3, 6], [4, 8], [5, 10]])
        #expect(result.usage == TokenUsage(inputTokens: 5, outputTokens: 0))
        #expect(result.modelID == "embed-1")
    }

    @Test func embedManyHandlesEmptyInputAndMissingMetadata() async throws {
        let recorder = ChunkRecorder()
        let model = TestEmbeddingModel(batchLimit: 2) { values in
            recorder.record(values)
            return EmbeddingBatch(embeddings: values.map { _ in [1] })
        }
        let empty = try await embedMany(model: model, values: [])
        #expect(empty.embeddings.isEmpty)
        #expect(empty.usage == nil)
        #expect(empty.modelID == model.identity.modelID)
        #expect(recorder.chunks.isEmpty)

        let single = try await embedMany(model: model, values: ["x"])
        #expect(single.embeddings == [[1]])
        #expect(single.usage == nil)
        #expect(single.modelID == model.identity.modelID)
    }

    @Test func usageIsOmittedWhenAnyBatchOmitsIt() async throws {
        let counter = Counter()
        let model = TestEmbeddingModel(batchLimit: 1) { values in
            let index = counter.next()
            return EmbeddingBatch(
                embeddings: values.map { _ in [1] },
                usage: index == 0 ? TokenUsage(inputTokens: 1) : nil,
                modelID: "m"
            )
        }
        let result = try await embedMany(model: model, values: ["a", "b"])
        #expect(result.usage == nil)
        #expect(result.embeddings.count == 2)
    }

    @Test func rejectsInvalidModelOutputsAndFailsWholeBatch() async {
        let wrongCount = TestEmbeddingModel(batchLimit: 2) { _ in
            EmbeddingBatch(embeddings: [[1]])
        }
        let countError = await expectThrown { try await embedMany(model: wrongCount, values: ["a", "b"]) }
        expectAIError(countError, kind: .malformedProtocol)

        let emptyVector = TestEmbeddingModel { _ in
            EmbeddingBatch(embeddings: [[]])
        }
        let emptyError = await expectThrown { try await embed(model: emptyVector, value: "a") }
        expectAIError(emptyError, kind: .malformedProtocol)

        let nonFinite = TestEmbeddingModel { _ in
            EmbeddingBatch(embeddings: [[Float.nan]])
        }
        let nonFiniteError = await expectThrown { try await embed(model: nonFinite, value: "a") }
        expectAIError(nonFiniteError, kind: .malformedProtocol)

        let inconsistent = TestEmbeddingModel(batchLimit: 1) { values in
            EmbeddingBatch(embeddings: values.map { _ in [Float](repeating: 1, count: values.first == "a" ? 2 : 3) })
        }
        let dimensionError = await expectThrown { try await embedMany(model: inconsistent, values: ["a", "b"]) }
        expectAIError(dimensionError, kind: .malformedProtocol)

        let conflictingModelID = TestEmbeddingModel(batchLimit: 1) { values in
            EmbeddingBatch(embeddings: values.map { _ in [1] }, modelID: values.first == "a" ? "m1" : "m2")
        }
        let modelIDError = await expectThrown { try await embedMany(model: conflictingModelID, values: ["a", "b"]) }
        expectAIError(modelIDError, kind: .malformedProtocol)

        let zeroLimit = TestEmbeddingModel(batchLimit: 0) { values in
            EmbeddingBatch(embeddings: values.map { _ in [1] })
        }
        let limitError = await expectThrown { try await embedMany(model: zeroLimit, values: ["a"]) }
        expectAIError(limitError, kind: .configuration)

        let providerError = AIError(kind: .providerStatus(500), message: "down")
        let failing = TestEmbeddingModel(batchLimit: 1) { values in
            if values.first == "b" {
                throw providerError
            }
            return EmbeddingBatch(embeddings: [[1]])
        }
        let thrown = await expectThrown { try await embedMany(model: failing, values: ["a", "b"]) }
        expectAIError(thrown, kind: .providerStatus(500))
    }
}

final class ChunkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[String]] = []

    var chunks: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func record(_ values: [String]) {
        lock.lock()
        storage.append(values)
        lock.unlock()
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let current = value
        value += 1
        return current
    }
}