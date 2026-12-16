#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit
import Testing
@testable import SwiftAgentKitApple

struct AppleTestInput: Codable, Sendable {
    let code: String
}

struct AppleTestOutput: Codable, Sendable {
    let city: String
}

@available(macOS 26.0, iOS 26.0, visionOS 26.0, *)
enum AppleTestSupport {
    static let identity = ModelIdentity(
        providerID: AppleFoundationModel.providerID,
        modelID: AppleFoundationModel.modelID
    )

    static func captureError<T>(_ body: () async throws -> T) async -> (any Error)? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error
        }
    }

    static func requireAIError<T>(_ body: () async throws -> T) async throws -> AIError {
        let error = await captureError(body)
        return try #require(error as? AIError)
    }

    static func entryTexts(_ entry: Transcript.Entry) -> [String] {
        let segments: [Transcript.Segment]
        switch entry {
        case .instructions(let instructions):
            segments = instructions.segments
        case .prompt(let prompt):
            segments = prompt.segments
        case .response(let response):
            segments = response.segments
        default:
            segments = []
        }
        var texts: [String] = []
        for segment in segments {
            if case .text(let text) = segment {
                texts.append(text.content)
            }
        }
        return texts
    }

    static func schemaJSON(_ schema: GenerationSchema) throws -> [String: Any] {
        let data = try JSONEncoder().encode(schema)
        let object = try JSONSerialization.jsonObject(with: data)
        return try #require(object as? [String: Any])
    }
}
#endif
