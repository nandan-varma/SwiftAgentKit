#if canImport(FoundationModels)
import Foundation
import FoundationModels
import SwiftAgentKit

/// Maps Apple availability states and framework errors to typed SwiftAgentKit errors.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum AppleModelAvailability {
    /// Returns an actionable typed error describing why Apple Foundation Models is unavailable.
    ///
    /// - Parameters:
    ///   - availability: The system language model availability value.
    ///   - identity: Model identity added to the error.
    /// - Returns: An actionable AIError when unavailable, or nil when the model is available.
    static func error(for availability: SystemLanguageModel.Availability, identity: ModelIdentity) -> AIError? {
        switch availability {
        case .available:
            return nil
        case .unavailable(let reason):
            return error(for: reason, identity: identity)
        }
    }

    /// Returns an actionable typed error for one unavailable reason.
    static func error(
        for reason: SystemLanguageModel.Availability.UnavailableReason,
        identity: ModelIdentity
    ) -> AIError {
        switch reason {
        case .deviceNotEligible:
            return AIError(
                kind: .unsupportedCapability,
                message: "This device is not eligible for Apple Intelligence, so Apple Foundation Models is unavailable.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .appleIntelligenceNotEnabled:
            return AIError(
                kind: .configuration,
                message: "Apple Intelligence is turned off. Enable it in Settings (Apple Intelligence & Siri), then try again.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .modelNotReady:
            return AIError(
                kind: .configuration,
                message: "The Apple Foundation Models model is not ready yet. It may still be downloading; try again once it finishes.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        @unknown default:
            return AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models is unavailable on this device.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }

    /// Checks the current system language model availability and throws when unavailable.
    static func requireAvailable(identity: ModelIdentity) throws {
        if let error = error(for: SystemLanguageModel.default.availability, identity: identity) {
            throw error
        }
    }
}

/// Maps errors thrown by Apple Foundation Models into SwiftAgentKit AIError values.
@available(iOS 26.0, macOS 26.0, visionOS 26.0, *)
enum FoundationModelErrorMapper {
    /// Classifies an error thrown by a language model session or response stream.
    ///
    /// Cancellation stays CancellationError. Tool call wrappers are unwrapped so typed SDK
    /// failures such as tool budget errors survive. Raw framework descriptions are not copied
    /// into default messages.
    static func map(_ error: any Error, identity: ModelIdentity) -> any Error {
        if error is CancellationError {
            return CancellationError()
        }
        if let toolCallError = error as? LanguageModelSession.ToolCallError {
            return map(toolCallError.underlyingError, identity: identity)
        }
        if let aiError = error as? AIError {
            return aiError.withContext(identity)
        }
        #if compiler(>=6.4)
        if #available(iOS 27.0, macOS 27.0, visionOS 27.0, *) {
            if let languageModelError = error as? LanguageModelError {
                return mapLanguageModelError(languageModelError, identity: identity)
            }
            if let sessionError = error as? LanguageModelSession.Error {
                return mapSessionError(sessionError, identity: identity)
            }
        }
        #endif
        if Task.isCancelled {
            return CancellationError()
        }
        #if compiler(<6.4)
        if let generationError = error as? LanguageModelSession.GenerationError {
            return mapLegacyGenerationError(generationError, identity: identity)
        }
        #else
        if let caseLabel = legacyGenerationErrorCaseLabel(error) {
            return mapLegacyCase(caseLabel, identity: identity)
        }
        #endif
        return AIError(
            kind: .providerRejected,
            message: "Apple Foundation Models failed to generate a response.",
            providerID: identity.providerID,
            modelID: identity.modelID
        )
    }

    /// Maps an OS 26 GenerationError case label to a typed error.
    static func mapLegacyCase(_ label: String?, identity: ModelIdentity) -> AIError {
        switch label {
        case "exceededContextWindowSize":
            return AIError(
                kind: .providerRejected,
                message: "The conversation exceeds the Apple Foundation Models context window.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "assetsUnavailable":
            return AIError(
                kind: .configuration,
                message: "Apple Foundation Models assets are unavailable. Wait for the model to finish downloading or re-enable Apple Intelligence, then try again.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "guardrailViolation":
            return AIError(
                kind: .refusal,
                message: "Apple Foundation Models blocked the request with its safety guardrails.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "unsupportedGuide":
            return AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support a generation guide used by this schema.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "unsupportedLanguageOrLocale":
            return AIError(
                kind: .unsupportedCapability,
                message: "The current language or locale is not supported by Apple Foundation Models.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "decodingFailure":
            return AIError(
                kind: .malformedProtocol,
                message: "Apple Foundation Models could not decode the generated output.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "rateLimited":
            return AIError(
                kind: .providerQuota,
                message: "Apple Foundation Models rate-limited the request.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "concurrentRequests":
            return AIError(
                kind: .configuration,
                message: "Another request is already running on the Apple Foundation Models session.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case "refusal":
            return AIError(
                kind: .refusal,
                message: "Apple Foundation Models refused the request.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        default:
            return AIError(
                kind: .providerRejected,
                message: "Apple Foundation Models failed to generate a response.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    private static func mapLanguageModelError(_ error: LanguageModelError, identity: ModelIdentity) -> AIError {
        switch error {
        case .contextSizeExceeded:
            return AIError(
                kind: .providerRejected,
                message: "The conversation exceeds the Apple Foundation Models context window.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .rateLimited:
            return AIError(
                kind: .providerQuota,
                message: "Apple Foundation Models rate-limited the request.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .guardrailViolation:
            return AIError(
                kind: .refusal,
                message: "Apple Foundation Models blocked the request with its safety guardrails.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .refusal:
            return AIError(
                kind: .refusal,
                message: "Apple Foundation Models refused the request.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .unsupportedCapability:
            return AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support this capability.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .unsupportedTranscriptContent:
            return AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support this transcript content.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .unsupportedGenerationGuide:
            return AIError(
                kind: .unsupportedCapability,
                message: "Apple Foundation Models does not support a generation guide used by this schema.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .unsupportedLanguageOrLocale:
            return AIError(
                kind: .unsupportedCapability,
                message: "The current language or locale is not supported by Apple Foundation Models.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .timeout:
            return AIError(
                kind: .timeout(.model),
                message: "Apple Foundation Models timed out while generating a response.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        @unknown default:
            return AIError(
                kind: .providerRejected,
                message: "Apple Foundation Models reported an unrecognized failure.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, *)
    private static func mapSessionError(_ error: LanguageModelSession.Error, identity: ModelIdentity) -> AIError {
        switch error {
        case .concurrentRequests:
            return AIError(
                kind: .configuration,
                message: "Another request is already running on the Apple Foundation Models session.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        case .transcriptMutationWhileResponding:
            return AIError(
                kind: .configuration,
                message: "The Apple Foundation Models transcript was mutated while a response was in progress.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        @unknown default:
            return AIError(
                kind: .providerRejected,
                message: "Apple Foundation Models reported an unrecognized session failure.",
                providerID: identity.providerID,
                modelID: identity.modelID
            )
        }
    }
    #endif

    #if compiler(<6.4)
    private static func mapLegacyGenerationError(
        _ error: LanguageModelSession.GenerationError,
        identity: ModelIdentity
    ) -> AIError {
        switch error {
        case .exceededContextWindowSize:
            return mapLegacyCase("exceededContextWindowSize", identity: identity)
        case .assetsUnavailable:
            return mapLegacyCase("assetsUnavailable", identity: identity)
        case .guardrailViolation:
            return mapLegacyCase("guardrailViolation", identity: identity)
        case .unsupportedGuide:
            return mapLegacyCase("unsupportedGuide", identity: identity)
        case .unsupportedLanguageOrLocale:
            return mapLegacyCase("unsupportedLanguageOrLocale", identity: identity)
        case .decodingFailure:
            return mapLegacyCase("decodingFailure", identity: identity)
        case .rateLimited:
            return mapLegacyCase("rateLimited", identity: identity)
        case .concurrentRequests:
            return mapLegacyCase("concurrentRequests", identity: identity)
        case .refusal:
            return mapLegacyCase("refusal", identity: identity)
        @unknown default:
            return mapLegacyCase(nil, identity: identity)
        }
    }
    #endif

    #if compiler(>=6.4)
    /// Identifies the deprecated OS 26 GenerationError by its runtime type and enum case label.
    ///
    /// Referencing the deprecated type directly would produce warnings when building with the
    /// macOS 27 SDK, so case labels are read through reflection for OS 26 runtime failures.
    private static func legacyGenerationErrorCaseLabel(_ error: any Error) -> String? {
        let typeName = String(reflecting: type(of: error))
        guard typeName == "FoundationModels.LanguageModelSession.GenerationError" else {
            return nil
        }
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else {
            return nil
        }
        return mirror.children.first?.label
    }
    #endif
}
#endif
