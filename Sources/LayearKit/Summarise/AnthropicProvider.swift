import Foundation

/// `LLMProvider` backed by the Anthropic Messages API.
public struct AnthropicProvider: LLMProvider {
    public let id = "anthropic"
    private let apiKey: String
    private let model: String
    private let session: URLSession

    public init(apiKey: String, model: String = "claude-sonnet-5", session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.session = session
    }

    public func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        let body = RequestBody(
            model: model,
            maxTokens: options.maxTokens,
            temperature: options.temperature,
            system: system,
            messages: [Message(role: "user", content: user)]
        )
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LayearError(code: .provider, message: "anthropic request failed: \(error.localizedDescription)")
        }

        try Self.checkStatus(response, data: data)
        return try Self.parse(data: data)
    }

    struct RequestBody: Encodable {
        let model: String
        let maxTokens: Int
        let temperature: Double
        let system: String
        let messages: [Message]
        enum CodingKeys: String, CodingKey { case model, maxTokens = "max_tokens", temperature, system, messages }
    }

    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct ResponseBody: Decodable {
        struct ContentBlock: Decodable {
            let type: String
            let text: String?
        }
        let content: [ContentBlock]
    }

    /// Extracted for testing response parsing without a network round-trip.
    static func parse(data: Data) throws -> String {
        let decoded: ResponseBody
        do {
            decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        } catch {
            throw LayearError(code: .provider, message: "anthropic: could not parse response body: \(error)")
        }
        return decoded.content.filter { $0.type == "text" }.compactMap(\.text).joined()
    }

    private static func checkStatus(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw LayearError(
                code: .auth,
                message: "anthropic authentication failed (HTTP \(http.statusCode))",
                hint: "layear config set anthropic.api_key <key>"
            )
        default:
            let body = String(decoding: data, as: UTF8.self)
            throw LayearError(code: .provider, message: "anthropic request failed (HTTP \(http.statusCode)): \(body)")
        }
    }
}
