import FolioWeftCore
import Foundation

/// A task refers to a model on one configured server. IDs can repeat across providers.
struct ModelChoice: Hashable, Codable {
    let profileID: UUID
    let modelID: String
}

enum ModelRoute: Equatable {
    case off
    case studio(String)
    case reviewed(ReviewedModel)

    var local: LMStudioModel? {
        guard case .studio(let id) = self else { return nil }
        return LMStudioModel(modelID: id.isEmpty ? nil : id)
    }

    var destination: ReviewedModel? {
        guard case .reviewed(let model) = self else { return nil }
        return model
    }
}

struct ModelProfile: Identifiable, Codable, Equatable {
    let id: UUID
    /// The built-in LM Studio server is the sole automatic route.
    let provider: ReviewedModel.Provider?
    var baseURL: String
    var modelIDs: [String]
    var credentialID: UUID?

    init(provider: ReviewedModel.Provider?, baseURL: String = "", modelIDs: [String] = []) {
        id = UUID()
        self.provider = provider
        self.baseURL = baseURL
        self.modelIDs = modelIDs
    }

    var choices: [ModelChoice] { modelIDs.map { ModelChoice(profileID: id, modelID: $0) } }

    func route(_ modelID: String) throws -> ModelRoute {
        guard let provider else { return .studio(modelID) }
        return .reviewed(try ReviewedModel(provider: provider, modelID: modelID, baseURL: baseURL,
                                           credentialID: credentialID))
    }

    var name: String {
        if provider == .custom { return baseURL }
        return provider?.name ?? "LM Studio"
    }

    var acceptsKey: Bool { provider != nil && provider != .ollama }

    func validate() throws {
        guard !modelIDs.isEmpty, Set(modelIDs).count == modelIDs.count,
              modelIDs.allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil &&
                  $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
              acceptsKey || credentialID == nil, provider == .custom || baseURL.isEmpty
        else { throw ModelSettingsError.models }
        for id in modelIDs { _ = try route(id) }
    }
}

/// Mac preferences contain routing choices and credential references only.
struct ModelPreferences: Codable, Equatable {
    var profiles: [ModelProfile]
    var filing: ModelChoice?
    var comparison: ModelChoice?

    init(localID: String = "", automaticFiling: Bool = true) {
        let local = ModelProfile(provider: nil, modelIDs: [localID])
        profiles = [local]
        filing = automaticFiling ? local.choices.first : nil
        comparison = local.choices.first
    }

    func route(_ choice: ModelChoice?) throws -> ModelRoute {
        guard let choice else { return .off }
        guard let profile = profiles.first(where: { $0.id == choice.profileID }),
              profile.modelIDs.contains(choice.modelID) else { throw ModelSettingsError.models }
        return try profile.route(choice.modelID)
    }

    mutating func update(_ profile: ModelProfile, remove: Bool = false) throws {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            let existing = profiles[index]
            guard existing.provider == profile.provider, existing.baseURL == profile.baseURL,
                  !remove || existing.provider != nil else { throw ModelSettingsError.models }
            if remove { profiles.remove(at: index) }
            else { profiles[index] = profile }
        } else {
            guard !remove else { throw ModelSettingsError.models }
            profiles.append(profile)
        }
        let choices = Set(profiles.flatMap(\.choices))
        if let filing, !choices.contains(filing) { self.filing = nil }
        if let comparison, !choices.contains(comparison) { self.comparison = nil }
        try validate()
    }

    private func validate() throws {
        guard Set(profiles.map(\.id)).count == profiles.count, profiles.contains(where: { $0.provider == nil })
        else { throw ModelSettingsError.models }
        var servers = Set<String>()
        for profile in profiles {
            try profile.validate()
            let endpoint = try profile.route(profile.modelIDs[0]).destination?.endpoint.absoluteString ?? "LM Studio"
            guard servers.insert(endpoint).inserted else { throw ModelSettingsError.duplicateServer }
        }
        _ = try route(filing)
        _ = try route(comparison)
    }

    private static let key = "generationModels"

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let stored = defaults.object(forKey: key) else { return Self() }
        guard let data = stored as? Data else { return Self(automaticFiling: false) }
        do {
            let decoder = JSONDecoder()
            if let value = try? decoder.decode(Self.self, from: data) {
                try value.validate()
                return value
            }
            // Upgrade the single-model settings without accessing Keychain or opening a vault.
            struct Legacy: Decodable {
                let automaticFiling: Bool
                let localID: String
                let provider: ReviewedModel.Provider?
                let comparisonID: String
                let baseURL: String
            }
            let old = try decoder.decode(Legacy.self, from: data)
            var value = Self(localID: old.localID, automaticFiling: old.automaticFiling)
            if let provider = old.provider {
                let profile = ModelProfile(provider: provider, baseURL: old.baseURL, modelIDs: [old.comparisonID])
                value.profiles.append(profile)
                value.comparison = profile.choices.first
            }
            try value.validate()
            return value
        } catch {
            // A damaged preference must never turn background requests back on.
            return Self(automaticFiling: false)
        }
    }

    func save(to defaults: UserDefaults = .standard) throws {
        try validate()
        defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
    }
}

enum ModelSettingsError: LocalizedError {
    case models, duplicateServer

    var errorDescription: String? {
        switch self {
        case .models: "Enter a unique model ID on each line."
        case .duplicateServer: "This server is already saved. Edit it to add more models."
        }
    }
}

extension ReviewedModel.Provider {
    var name: String {
        switch self {
        case .ollama: "Ollama"
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic · Claude"
        case .gemini: "Google · Gemini"
        case .deepSeek: "DeepSeek"
        case .groq: "Groq"
        case .mistral: "Mistral"
        case .openRouter: "OpenRouter"
        case .custom: "Other OpenAI-compatible server"
        }
    }
}

extension ReviewedModel {
    var name: String {
        guard provider == .custom, let host = endpoint.host() else { return provider.name }
        return host + (endpoint.port.map { ":\($0)" } ?? "")
    }
}
