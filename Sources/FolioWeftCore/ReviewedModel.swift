import Foundation

/// A destination requiring approval for each request. It cannot satisfy
/// LocalModelProvider, which also runs automatic and blind filing checks.
public struct ReviewedModel: Equatable, Sendable {
    public enum Provider: String, Codable, CaseIterable, Sendable {
        case ollama, openAI, anthropic, gemini, deepSeek, groq, mistral, openRouter, custom

        public var baseURL: String? {
            switch self {
            case .ollama: "http://127.0.0.1:11434/v1"
            case .openAI: "https://api.openai.com/v1"
            case .anthropic: "https://api.anthropic.com/v1"
            case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
            case .deepSeek: "https://api.deepseek.com"
            case .groq: "https://api.groq.com/openai/v1"
            case .mistral: "https://api.mistral.ai/v1"
            case .openRouter: "https://openrouter.ai/api/v1"
            case .custom: nil
            }
        }

        public var requiresKey: Bool { self != .ollama && self != .custom }
    }

    public let provider: Provider
    public let endpoint: URL
    public let modelID: String
    /// Opaque reference only. The app binds it to this provider and exact endpoint.
    public let credentialID: UUID?
    static let comparisonBudget = ModelContextBudget(contextTokens: 4096, outputTokens: 1024)
    static let filingBudget = ModelContextBudget(contextTokens: 4096, outputTokens: 512)

    public init(provider: Provider, modelID: String, baseURL: String = "", credentialID: UUID? = nil) throws {
        self.provider = provider
        self.credentialID = credentialID
        let identifier = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty,
              identifier.rangeOfCharacter(from: .controlCharacters) == nil else { throw ConfigurationError.model }
        self.modelID = identifier

        let base = provider.baseURL ?? baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: base, encodingInvalidCharacters: false),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)),
              !parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix("chat/completions")
        else { throw ConfigurationError.address }
        if parts.scheme == "http" { parts.host = "127.0.0.1" }
        guard let url = parts.url else { throw ConfigurationError.address }
        endpoint = url.appending(path: "chat/completions")
    }

    package static func validatedKey(_ apiKey: String) throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ConfigurationError.key
        }
        return key
    }

    /// The secret lives only in the outgoing header. The inspected bytes never change.
    func call(for request: PreparedModelRequest, apiKey: String,
              budget: ModelContextBudget = comparisonBudget) throws -> URLRequest {
        guard request.modelID == modelID, request.requestJSON.count <= budget.inputBytes else {
            throw LocalModelError.invalidRequest
        }
        var call = ChatCompletions.post(request, to: endpoint)
        if provider.requiresKey || credentialID != nil || !apiKey.isEmpty {
            try call.setValue("Bearer " + Self.validatedKey(apiKey), forHTTPHeaderField: "Authorization")
        }
        return call
    }

    enum ConfigurationError: LocalizedError {
        case model, address, key

        var errorDescription: String? {
            switch self {
            case .model: "Enter the model ID your server accepts."
            case .address: "Use an HTTPS base URL or HTTP on 127.0.0.1. Leave out credentials, query, fragment and /chat/completions."
            case .key: "Enter a valid API key without spaces."
            }
        }
    }
}
