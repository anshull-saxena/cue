import Foundation
import Providers

/// OpenAI settings from Connect a Model. A key that passed Check Model is also kept in the Keychain; the model and effort
/// are kept between launches in the app's defaults.
struct ProviderDraft: Equatable {
    static let host = "api.openai.com"
    static let environmentName = "OPENAI_API_KEY"
    static let defaultModel = OpenAIModel.terra.id

    /// Another model starts at `low` again, so it never keeps an effort it does not take, and a higher one is a new choice.
    var model = ProviderDraft.defaultModel { didSet { if model != oldValue { effort = .standard } } }
    var key = ""
    var effort = ReasoningEffort.standard

    /// What the effort picker offers for this model.
    var efforts: [ReasoningEffort] { OpenAIModel.efforts(for: model) }

    /// A pasted key wins over OPENAI_API_KEY.
    func resolvedKey(environment: [String: String]) -> String? {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        let stored = environment[Self.environmentName]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored?.isEmpty == false ? stored : nil
    }

    func config(environment: [String: String]) -> Result<ProviderConfig, SetupProblem> {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .failure(.missingModel) }
        guard let apiKey = resolvedKey(environment: environment) else { return .failure(.missingKey) }
        let config = ProviderConfig(model: name, apiKey: apiKey, effort: effort)
        guard config.supportsEffort else { return .failure(.unsupportedEffort) }
        return .success(config)
    }
}

extension ProviderDraft {
    /// The model and effort kept from an earlier launch. Nothing kept, or nothing this model takes, starts as a new setup.
    init(model: String?, effort: String?) {
        self.init()
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.model = model }
        if let kept = effort.flatMap(ReasoningEffort.init(rawValue:)), efforts.contains(kept) { self.effort = kept }
    }
}

enum SetupProblem: Error, Equatable {
    case missingModel
    case missingKey
    case unsupportedEffort

    var message: String {
        switch self {
        case .missingModel: return "Enter an OpenAI model that can read images."
        case .missingKey: return "Paste an OpenAI key, or launch Open Voice Cursor with \(ProviderDraft.environmentName) set."
        case .unsupportedEffort: return "This model does not take that reasoning effort. Choose another one."
        }
    }
}
