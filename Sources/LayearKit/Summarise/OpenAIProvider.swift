import Foundation

/// `LLMProvider` backed by the OpenAI chat completions API.
public struct OpenAIProvider: LLMProvider {
    public let id = "openai"
    private let apiKey: String
    private let model: String
    private let session: URLSession

    public init(apiKey: String, model: String = "gpt-4o-mini", session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.session = session
    }

    public func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        let body = RequestBody(
            model: model,
            messages: [Message(role: "system", content: system), Message(role: "user", content: user)],
            temperature: options.temperature,
            maxTokens: options.maxTokens
        )
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw LayearError(code: .provider, message: "openai request failed: \(error.localizedDescription)")
        }

        try Self.checkStatus(response, data: data)
        return try Self.parse(data: data)
    }

    struct RequestBody: Encodable {
        let model: String
        let messages: [Message]
        let temperature: Double
        let maxTokens: Int
        enum CodingKeys: String, CodingKey { case model, messages, temperature, maxTokens = "max_tokens" }
    }

    struct Message: Encodable {
        let role: String
        let content: String
    }

    struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Msg: Decodable { let content: String }
            let message: Msg
        }
        let choices: [Choice]
    }

    /// Extracted for testing response parsing without a network round-trip.
    static func parse(data: Data) throws -> String {
        let decoded: ResponseBody
        do {
            decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        } catch {
            throw LayearError(code: .provider, message: "openai: could not parse response body: \(error)")
        }
        guard let content = decoded.choices.first?.message.content else {
            throw LayearError(code: .provider, message: "openai: response contained no choices")
        }
        return content
    }

    private static func checkStatus(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        switch http.statusCode {
        case 200..<300:
            return
        case 401, 403:
            throw LayearError(
                code: .auth,
                message: "openai authentication failed (HTTP \(http.statusCode))",
                hint: "layear config set openai.api_key <key>"
            )
        default:
            let body = String(decoding: data, as: UTF8.self)
            throw LayearError(code: .provider, message: "openai request failed (HTTP \(http.statusCode)): \(body)")
        }
    }
}
