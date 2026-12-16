import Foundation

/// An immutable registry of app-configured model aliases.
///
/// Unknown aliases throw a configuration error. There is no hidden default, discovery request
/// or provider fallback.
public struct ModelRegistry: Sendable {
    private let languageModels: [String: any LanguageModel]
    private let embeddingModels: [String: any EmbeddingModel]

    /// Creates a registry from alias-to-model maps.
    public init(
        languageModels: [String: any LanguageModel] = [:],
        embeddingModels: [String: any EmbeddingModel] = [:]
    ) {
        self.languageModels = languageModels
        self.embeddingModels = embeddingModels
    }

    /// Resolves a configured language model alias.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` for unknown aliases.
    public func languageModel(named name: String) throws -> any LanguageModel {
        guard let model = languageModels[name] else {
            throw AIError(kind: .configuration, message: "No language model is registered for alias '\(name)'.")
        }
        return model
    }

    /// Resolves a configured embedding model alias.
    ///
    /// - Throws: An ``AIError`` with kind ``AIError/Kind/configuration`` for unknown aliases.
    public func embeddingModel(named name: String) throws -> any EmbeddingModel {
        guard let model = embeddingModels[name] else {
            throw AIError(kind: .configuration, message: "No embedding model is registered for alias '\(name)'.")
        }
        return model
    }

    /// Sorted language model aliases.
    public var languageModelAliases: [String] {
        languageModels.keys.sorted()
    }

    /// Sorted embedding model aliases.
    public var embeddingModelAliases: [String] {
        embeddingModels.keys.sorted()
    }
}