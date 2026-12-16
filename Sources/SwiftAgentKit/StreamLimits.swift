import Foundation

/// Bounds applied while a provider streams one model step.
public struct StreamLimits: Sendable, Hashable, Codable {
    /// Maximum cumulative UTF-8 bytes of streamed text, refusal text, tool arguments and
    /// thinking captured for one model step. Defaults to 8 MiB.
    public var maxStepBytes: Int

    /// Creates streaming accumulation limits.
    ///
    /// - Parameter maxStepBytes: Maximum cumulative bytes accumulated for one step.
    ///   Defaults to 8 MiB.
    public init(maxStepBytes: Int = 8_388_608) {
        self.maxStepBytes = maxStepBytes
    }

    /// Default streaming limits: 8 MiB accumulated per step.
    public static let `default` = StreamLimits()

    package func validate(providerID: String, modelID: String? = nil) throws {
        guard maxStepBytes > 0 else {
            throw AIError(
                kind: .configuration,
                message: "StreamLimits.maxStepBytes must be greater than zero.",
                providerID: providerID,
                modelID: modelID
            )
        }
    }
}

package struct StreamByteBudget: Sendable {
    package let limit: Int
    package private(set) var usedBytes = 0

    package init(limit: Int) {
        self.limit = limit
    }

    package mutating func consume(_ text: String, providerID: String, modelID: String, requestID: String? = nil) throws {
        let bytes = text.utf8.count
        guard usedBytes <= limit, bytes <= limit - usedBytes else {
            throw AIError(
                kind: .streamCapacity,
                message: "Streamed model output exceeded the per-step limit of \(limit) bytes.",
                providerID: providerID,
                modelID: modelID,
                requestID: requestID
            )
        }
        usedBytes += bytes
    }
}
