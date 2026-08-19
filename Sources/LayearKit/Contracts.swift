import Foundation

public enum ExitCode: Int32 {
    case ok = 0, unexpected = 1, usage = 2, nothingToDo = 3, auth = 4, provider = 5, audio = 6, partial = 7
    public var slug: String { switch self { case .ok: "ok"; case .unexpected: "unexpected"; case .usage: "usage"; case .nothingToDo: "nothing-to-do"; case .auth: "auth"; case .provider: "provider"; case .audio: "audio"; case .partial: "partial" } }
}

public struct LayearError: Error {
    public let code: ExitCode
    public let message: String
    public let hint: String?
    public init(code: ExitCode, message: String, hint: String? = nil) { self.code = code; self.message = message; self.hint = hint }
}

public struct RecordingMetadata: Sendable, Equatable {
    public let appleUUID: String
    public let title: String?
    public let recordedAt: Date
    public let durationS: Double
    public let applePath: String
    public let folder: String?
    public init(appleUUID: String, title: String?, recordedAt: Date, durationS: Double, applePath: String, folder: String?) { self.appleUUID = appleUUID; self.title = title; self.recordedAt = recordedAt; self.durationS = durationS; self.applePath = applePath; self.folder = folder }
}

public struct Segment: Codable, Sendable, Equatable {
    public let start: Double
    public let end: Double
    public let text: String
    public let speaker: String?
    public init(start: Double, end: Double, text: String, speaker: String? = nil) { self.start = start; self.end = end; self.text = text; self.speaker = speaker }
    enum CodingKeys: String, CodingKey { case start, end, text, speaker }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(start, forKey: .start); try c.encode(end, forKey: .end); try c.encode(text, forKey: .text)
        try c.encode(speaker, forKey: .speaker)   // encodes explicit null — sidecar contract requires the key present
    }
}

public struct Transcript: Codable, Sendable, Equatable {
    public let provider: String
    public let language: String
    public let segments: [Segment]
    public let costUSD: Double
    public init(provider: String, language: String, segments: [Segment], costUSD: Double) { self.provider = provider; self.language = language; self.segments = segments; self.costUSD = costUSD }
    enum CodingKeys: String, CodingKey { case provider, language, segments, costUSD = "cost_usd" }
    public var plainText: String { segments.map(\.text).joined(separator: " ") }
}

public enum AudioInput: Sendable { case original, wav16kMono }

public struct TranscriptionRequest: Sendable {
    public let audioURL: URL
    public let locale: Locale
    public let keyterms: [String]
    public let durationHint: TimeInterval
    public init(audioURL: URL, locale: Locale, keyterms: [String] = [], durationHint: TimeInterval = 0) { self.audioURL = audioURL; self.locale = locale; self.keyterms = keyterms; self.durationHint = durationHint }
}

public protocol TranscriptionProvider: Sendable {
    var id: String { get }
    var isLocal: Bool { get }
    var preferredInput: AudioInput { get }
    func transcribe(_ req: TranscriptionRequest) async throws -> Transcript
}

public struct ActionItem: Codable, Sendable, Equatable {
    public let text: String
    public let owner: String?
    public let due: String?
    public init(text: String, owner: String? = nil, due: String? = nil) { self.text = text; self.owner = owner; self.due = due }
}

public struct SummaryJSON: Codable, Sendable, Equatable {
    public let type: String            // "meeting" | "memo" | "other"
    public let tldr: String
    public let decisions: [String]
    public let actionItems: [ActionItem]
    public let topics: [String]
    public init(type: String, tldr: String, decisions: [String], actionItems: [ActionItem], topics: [String]) { self.type = type; self.tldr = tldr; self.decisions = decisions; self.actionItems = actionItems; self.topics = topics }
    enum CodingKeys: String, CodingKey { case type, tldr, decisions, actionItems = "action_items", topics }
}

public struct LLMOptions: Sendable {
    public let maxTokens: Int
    public let temperature: Double
    public init(maxTokens: Int = 4096, temperature: Double = 0.2) { self.maxTokens = maxTokens; self.temperature = temperature }
}

public protocol LLMProvider: Sendable {
    var id: String { get }
    func complete(system: String, user: String, options: LLMOptions) async throws -> String
}

public enum StageKind: String, Sendable, CaseIterable { case transcribe, summarise, render }
public enum StageStatus: String, Sendable { case queued, running, succeeded, failed }
