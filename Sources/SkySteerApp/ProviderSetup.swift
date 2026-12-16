import Foundation
import Providers

/// OpenAI settings from Connect a Model. A key that passed Check Model is also kept in the Keychain; the rest lives in
/// memory for this launch only.
struct ProviderDraft: Equatable {
    static let host = "api.openai.com"
    static let environmentName = "OPENAI_API_KEY"
    static let defaultModel = "gpt-6.1-terra"

    /// Another model starts at the standard speed again; whether Quick suits it is a new choice.
    var model = ProviderDraft.defaultModel { didSet { if model != oldValue { executeSpeed = .standard } } }
    var key = ""
    var executeSpeed = ExecuteSpeed.standard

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
        return .success(ProviderConfig(model: name, apiKey: apiKey, executeSpeed: executeSpeed))
    }
}

enum SetupProblem: Error, Equatable {
    case missingModel
    case missingKey

    var message: String {
        switch self {
        case .missingModel: return "Enter an OpenAI model that can read images."
        case .missingKey: return "Paste an OpenAI key, or launch SkySteer with \(ProviderDraft.environmentName) set."
        }
    }
}
