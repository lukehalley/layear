import Foundation

/// `LLMProvider` backed by a local Ollama daemon.
public struct OllamaProvider: LLMProvider {
    public let id = "ollama"
    private let host: URL
    private let model: String
    private let session: URLSession

    public init(host: URL = URL(string: "http://127.0.0.1:11434")!, model: String = "llama3.1:8b", session: URLSession = .shared) {
        self.host = host
        self.model = model
        self.session = session
    }

    public func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        let url = host.appendingPathComponent("api/chat")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        let body = RequestBody(
            model: model,
            messages: [Message(role: "system", content: system), Message(role: "user", content: user)],
            stream: false,
            format: "json"
        )
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Self.isConnectionRefused(error) {
                throw LayearError(
                    code: .provider,
                    message: "could not connect to Ollama at \(host.absoluteString): \(error.localizedDescription)",
                    hint: "start Ollama or configure a cloud provider"
                )
            }
            throw LayearError(code: .provider, message: "ollama request failed: \(error.localizedDescription)")
        }

        try Self.checkStatus(response, data: data)
        return try Self.parse(data: data)
    }

    struct RequestBody: Encodable {
        let model: String
        let messages: [Message]
        let stream: Bool
        let format: String
    }

    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct ResponseBody: Decodable {
        struct Msg: Decodable { let content: String }
        let message: Msg
    }

    /// Extracted for testing response parsing without a network round-trip.
    static func parse(data: Data) throws -> String {
        do {
            return try JSONDecoder().decode(ResponseBody.self, from: data).message.content
        } catch {
            throw LayearError(code: .provider, message: "ollama: could not parse response body: \(error)")
        }
    }

    private static func isConnectionRefused(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            && (nsError.code == NSURLErrorCannotConnectToHost || nsError.code == NSURLErrorNetworkConnectionLost)
    }

    private static func checkStatus(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw LayearError(
                code: .auth,
                message: "ollama authentication failed (HTTP \(http.statusCode))",
                hint: "layear config set ollama.api_key <key>"
            )
        default:
            let body = String(decoding: data, as: UTF8.self)
            throw LayearError(code: .provider, message: "ollama request failed (HTTP \(http.statusCode)): \(body)")
        }
    }
}
