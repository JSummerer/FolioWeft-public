import CFNetwork
import Foundation

/// One stateless, non-streaming transport. Never follow a redirect with note
/// contents or credentials, even when the response comes from a local server.
enum ChatCompletions {
    /// Choose the wire format before sizing the request. The transport must
    /// never patch the JSON after the owner has reviewed it.
    struct Body: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }

        let model: String
        let messages: [Message]
        let stream = false
        let max_tokens: Int?
        let max_completion_tokens: Int?
        let temperature: Double?
        let store: Bool?
        let provider: [String: Bool]?

        init(model: String, instructions: String, context: Data, outputTokens: Int,
             provider: ReviewedModel.Provider?) {
            self.model = model
            messages = [
                Message(role: "system", content: instructions),
                Message(role: "user", content: String(decoding: context, as: UTF8.self)),
            ]
            let modernLimit = provider == .openAI || provider == .groq
            max_tokens = modernLimit ? nil : outputTokens
            max_completion_tokens = modernLimit ? outputTokens : nil
            // Preserve the local fixture. Some reasoning models reject a temperature.
            temperature = provider == nil ? 0 : nil
            store = provider == .openAI ? false : nil
            self.provider = provider == .openRouter ? ["allow_fallbacks": false] : nil
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: false,
            kCFNetworkProxiesHTTPSEnable as String: false,
            kCFNetworkProxiesSOCKSEnable as String: false,
            kCFNetworkProxiesProxyAutoConfigEnable as String: false,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: false,
        ]
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func post(_ request: PreparedModelRequest, to endpoint: URL) -> URLRequest {
        var call = URLRequest(url: endpoint)
        call.httpMethod = "POST"
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.httpBody = request.requestJSON
        return call
    }

    enum Failure: LocalizedError {
        case unreachable, status(Int)

        var errorDescription: String? {
            switch self {
            case .unreachable: "Couldn’t reach the model server. Check the address and connection."
            case .status(401), .status(403): "The server refused access. Check the key and model permissions."
            case .status(429): "The provider’s rate or usage limit was reached."
            case .status(300..<400): "The server requested a redirect. Check the base URL."
            case .status(let code): "The model server returned HTTP \(code). Check the model ID and Chat Completions support."
            }
        }
    }

    static func send(_ call: URLRequest) async throws -> String {
        try Task.checkCancellation()
        let (bytes, response): (Data, URLResponse)
        do {
            (bytes, response) = try await Self.session.data(for: call)
        } catch {
            try Task.checkCancellation()
            throw Failure.unreachable
        }
        guard let http = response as? HTTPURLResponse, http.url == call.url else { throw Failure.unreachable }
        guard http.statusCode == 200 else { throw Failure.status(http.statusCode) }
        return try Self.answer(from: bytes)
    }

    static func answer(from reply: Data) throws -> String {
        guard let choice = try? JSONDecoder().decode(Response.self, from: reply).choices.first else {
            throw LocalModelError.invalidResponse
        }
        if choice.finish_reason == "length" { throw LocalModelError.answerCutOff }
        guard choice.finish_reason == "stop", let content = choice.message?.content,
              content.contains(where: { !$0.isWhitespace }) else { throw LocalModelError.invalidResponse }
        return content
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }

            let finish_reason: String
            let message: Message?
        }

        let choices: [Choice]
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
