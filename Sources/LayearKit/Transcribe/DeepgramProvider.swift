import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Remote speech-to-text via Deepgram's pre-recorded `/v1/listen` endpoint.
public struct DeepgramProvider: TranscriptionProvider {
    /// Fixed regardless of the `model` override, so sidecars stay comparable across runs.
    public static let providerID = "deepgram.nova-3"

    /// Deepgram's published pre-recorded Nova rate, USD per minute of audio (2025 pricing page).
    /// This is an estimate for display and budgeting only — it is not billing truth.
    public static let usdPerMinute = 0.0043

    public var id: String { Self.providerID }
    public let isLocal = false
    public let preferredInput: AudioInput = .wav16kMono

    private let apiKey: String
    private let model: String
    private let session: URLSession

    public init(apiKey: String, model: String = "nova-3", session: URLSession = .shared) {
        self.apiKey = apiKey
        self.model = model
        self.session = session
    }

    public func transcribe(_ req: TranscriptionRequest) async throws -> Transcript {
        let audio: Data
        do {
            audio = try Data(contentsOf: req.audioURL)
        } catch {
            throw LayearError(
                code: .audio,
                message: "could not read audio at \(req.audioURL.path): \(error.localizedDescription)",
                hint: "confirm the file exists and is readable"
            )
        }

        let request = try Self.makeRequest(apiKey: apiKey, model: model, keyterms: req.keyterms)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: audio)
        } catch {
            throw LayearError(
                code: .provider,
                message: "could not reach Deepgram: \(error.localizedDescription)",
                hint: "check network connectivity, or transcribe on-device: layear config set stt.provider apple"
            )
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if let error = Self.mapStatus(status, body: data) { throw error }

        return try Self.parse(data: data, durationHint: req.durationHint)
    }

    // MARK: - Request construction

    static func makeRequest(apiKey: String, model: String, keyterms: [String]) throws -> URLRequest {
        var components = URLComponents(string: "https://api.deepgram.com/v1/listen")!
        var items = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "utterances", value: "true"),
        ]
        items.append(contentsOf: keyterms.map { URLQueryItem(name: "keyterm", value: $0) })
        components.queryItems = items

        guard let url = components.url else {
            throw LayearError(
                code: .provider,
                message: "could not build the Deepgram request URL",
                hint: "check the model name and keyterms for invalid characters"
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        return request
    }

    // MARK: - Error mapping

    /// Maps an HTTP status to a `LayearError`, or `nil` when the response is a success.
    /// Split out from `transcribe` so the mapping is exercisable without a live request.
    static func mapStatus(_ status: Int, body: Data) -> LayearError? {
        switch status {
        case 200..<300:
            return nil
        case 401, 403:
            return LayearError(
                code: .auth,
                message: "Deepgram rejected the API key (HTTP \(status))",
                hint: "layear config set deepgram.api_key <key>"
            )
        case 429:
            return LayearError(
                code: .provider,
                message: "Deepgram rate limited the request (HTTP 429)",
                hint: "wait and retry, or transcribe on-device: layear config set stt.provider apple"
            )
        case 500...599:
            return LayearError(
                code: .provider,
                message: "Deepgram returned a server error (HTTP \(status))",
                hint: "wait and retry, or transcribe on-device: layear config set stt.provider apple"
            )
        default:
            return LayearError(
                code: .provider,
                message: "Deepgram request failed (HTTP \(status)): \(excerpt(body))",
                hint: "check the model name and audio format, or transcribe on-device: layear config set stt.provider apple"
            )
        }
    }

    /// A single-line, length-capped rendering of a response body for error messages.
    static func excerpt(_ body: Data, limit: Int = 300) -> String {
        let text = String(decoding: body.prefix(4096), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "<empty response body>" }
        return text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    // MARK: - Response parsing

    private struct Payload: Decodable {
        struct Results: Decodable {
            struct Channel: Decodable {
                let detectedLanguage: String?
                enum CodingKeys: String, CodingKey { case detectedLanguage = "detected_language" }
            }

            struct Utterance: Decodable {
                let start: Double
                let end: Double
                let transcript: String
            }

            let channels: [Channel]?
            let utterances: [Utterance]?
        }

        let results: Results?
    }

    /// Turns a Deepgram `/v1/listen` body into a `Transcript`. Network-free by design.
    static func parse(data: Data, durationHint: TimeInterval) throws -> Transcript {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw LayearError(
                code: .provider,
                message: "could not decode the Deepgram response: \(error.localizedDescription)",
                hint: "retry; if it persists, transcribe on-device: layear config set stt.provider apple"
            )
        }

        guard let utterances = payload.results?.utterances else {
            throw LayearError(
                code: .provider,
                message: "Deepgram response contained no utterances: \(excerpt(data))",
                hint: "confirm the request set utterances=true and the audio was not silent"
            )
        }

        // Deepgram never returns diarisation labels unless diarize=true, which we do not request.
        let segments = utterances.map {
            Segment(start: $0.start, end: $0.end, text: $0.transcript, speaker: nil)
        }

        return Transcript(
            provider: providerID,
            language: payload.results?.channels?.first?.detectedLanguage ?? "en",
            segments: segments,
            costUSD: (durationHint / 60.0) * usdPerMinute
        )
    }
}
