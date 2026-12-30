import Foundation

public struct ModelContextBudget: Sendable {
    public let contextTokens: Int
    public let outputTokens: Int
    public let framingTokens: Int

    public init(contextTokens: Int, outputTokens: Int = 128, framingTokens: Int = 128) {
        self.contextTokens = contextTokens
        self.outputTokens = outputTokens
        self.framingTokens = framingTokens
    }

    public var inputBytes: Int {
        guard contextTokens > 0, outputTokens > 0, outputTokens < contextTokens,
              framingTokens >= 0, framingTokens < contextTokens - outputTokens else { return 0 }
        return contextTokens - outputTokens - framingTokens
    }
}

public struct PreparedModelRequest: Codable, Equatable, Sendable {
    public let modelID: String
    /// The exact UTF-8 bytes of the Chat Completions request, including the instructions.
    public let requestJSON: Data
    /// The exact UTF-8 bytes embedded as the user message.
    public let contextJSON: Data
    public let complete: Bool
}

public protocol LocalModelProvider: Sendable {
    var modelID: String { get }
    var budget: ModelContextBudget { get }
    var explanationBudget: ModelContextBudget { get }
    func complete(_ request: PreparedModelRequest) async throws -> String
}

public extension LocalModelProvider {
    var explanationBudget: ModelContextBudget { budget }
}

actor ModelRequestReceipt {
    private(set) var request: PreparedModelRequest?

    func record(_ request: PreparedModelRequest) { self.request = request }
}

public enum LocalModelError: LocalizedError, Equatable {
    case contextTooSmall
    case invalidRequest
    case unavailable
    case invalidResponse
    /// The model reached its output limit. Thinking before the answer counts towards it.
    case answerCutOff

    public var errorDescription: String? {
        switch self {
        case .contextTooSmall: "The selected model’s context is too small for this request."
        case .invalidRequest: "This request does not match the selected model."
        case .unavailable: "The selected model is unavailable on the local LM Studio server."
        case .invalidResponse: "The model did not return a complete answer."
        case .answerCutOff: "The model ran out of room before it finished. A model that thinks first can use it all up. Try one that answers directly."
        }
    }
}

public struct LMStudioModel: LocalModelProvider {
    public let modelID: String
    public let budget = ModelContextBudget(contextTokens: LMStudioModel.contextWindow, outputTokens: 512)
    public let explanationBudget = ModelContextBudget(contextTokens: LMStudioModel.contextWindow, outputTokens: 1024)

    private static let contextWindow = 4096
    private let endpoint: URL

    public init(modelID: String? = nil) {
        self.init(modelID: modelID, loopbackPort: 1234)
    }

    /// An isolated live check can use a separate listener without touching
    /// the desktop app's provider. The host and redirect rules stay fixed.
    init(modelID: String?, loopbackPort: UInt16) {
        endpoint = URL(string: "http://127.0.0.1:\(loopbackPort)/v1/chat/completions")!
        let selected = modelID ?? ProcessInfo.processInfo.environment["FOLIOWEFT_LOCAL_MODEL_ID"]
        let identifier = selected?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.modelID = identifier.isEmpty ? "folioweft-local" : identifier
    }

    public func complete(_ request: PreparedModelRequest) async throws -> String {
        guard request.modelID == modelID, request.requestJSON.count <= budget.inputBytes else {
            throw LocalModelError.invalidRequest
        }
        do {
            return try await ChatCompletions.send(ChatCompletions.post(request, to: endpoint))
        } catch is ChatCompletions.Failure {
            throw LocalModelError.unavailable
        }
    }
}
