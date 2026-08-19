import Foundation

/// Turns a transcript into structured notes via an `LLMProvider`.
///
/// Very short or empty transcripts short-circuit without a network call.
/// Long transcripts (> 100_000 chars) are split into overlapping time
/// windows, summarised independently, then merged with one extra call.
/// Any LLM output that fails to decode as `SummaryJSON` gets exactly one
/// repair round-trip before the whole operation gives up.
public struct Summariser {
    private static let wordCountThreshold = 20
    private static let chunkCharThreshold = 100_000
    private static let repairSystemPrompt = "Return ONLY a valid JSON object matching the required schema. Fix this output:"
    private static let validTypes: Set<String> = ["meeting", "memo", "other"]

    private let provider: any LLMProvider
    private let options: LLMOptions

    public init(provider: any LLMProvider, options: LLMOptions = .init()) {
        self.provider = provider
        self.options = options
    }

    public func summarise(meta: RecordingMetadata, transcript: Transcript) async throws -> SummaryJSON {
        let text = transcript.plainText
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return SummaryJSON(type: "memo", tldr: "No speech detected.", decisions: [], actionItems: [], topics: [])
        }

        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace }).count
        if wordCount < Self.wordCountThreshold {
            return SummaryJSON(type: "memo", tldr: "Too short to summarise.", decisions: [], actionItems: [], topics: [])
        }

        if text.count > Self.chunkCharThreshold {
            return try await summariseChunked(meta: meta, transcript: transcript)
        }

        let user = Prompt.user(meta: meta, transcriptText: text)
        let raw = try await provider.complete(system: Prompt.system, user: user, options: options)
        return try await parseWithRepair(raw)
    }

    // MARK: - Chunked path

    private func summariseChunked(meta: RecordingMetadata, transcript: Transcript) async throws -> SummaryJSON {
        let windows = Self.chunkWindows(segments: transcript.segments)
        let total = windows.count

        var partSummaries: [SummaryJSON] = []
        partSummaries.reserveCapacity(total)

        for (index, window) in windows.enumerated() {
            let windowText = window.map(\.text).joined(separator: " ")
            let user = Prompt.user(meta: meta, transcriptText: windowText, part: (index + 1, total))
            let raw = try await provider.complete(system: Prompt.system, user: user, options: options)
            let json = try await parseWithRepair(raw)
            partSummaries.append(json)
        }

        let encoder = JSONEncoder()
        let numbered = try partSummaries.enumerated().map { index, json -> String in
            let data = try encoder.encode(json)
            return "Part \(index + 1):\n\(String(decoding: data, as: UTF8.self))"
        }
        let mergeUser = numbered.joined(separator: "\n\n")
        let mergeRaw = try await provider.complete(system: Prompt.merge, user: mergeUser, options: options)
        return try await parseWithRepair(mergeRaw)
    }

    /// Splits `segments` into windows of at most `windowSeconds` of audio
    /// time (measured from each segment's `start`, relative to the first
    /// segment), with the last `overlapSeconds` of each window repeated at
    /// the start of the next.
    static func chunkWindows(segments: [Segment], windowSeconds: Double = 1800, overlapSeconds: Double = 120) -> [[Segment]] {
        guard let firstStart = segments.first?.start else { return [] }

        // First pass: group into non-overlapping windows, tracking the
        // relative-time boundary each window was cut at so the overlap pass
        // knows exactly how far back to reach into the previous window.
        var baseWindows: [[Segment]] = []
        var boundaries: [Double] = []
        var current: [Segment] = []
        var boundary = windowSeconds

        for segment in segments {
            let rel = segment.start - firstStart
            if rel >= boundary, !current.isEmpty {
                baseWindows.append(current)
                boundaries.append(boundary)
                current = []
                while rel >= boundary { boundary += windowSeconds }
            }
            current.append(segment)
        }
        if !current.isEmpty {
            baseWindows.append(current)
            boundaries.append(boundary)
        }

        guard baseWindows.count > 1 else { return baseWindows }

        var result: [[Segment]] = [baseWindows[0]]
        for i in 1..<baseWindows.count {
            let prevWindow = baseWindows[i - 1]
            let prevBoundary = boundaries[i - 1]
            let overlapStart = prevBoundary - overlapSeconds
            let overlapSegments = prevWindow.filter { ($0.start - firstStart) >= overlapStart }
            result.append(overlapSegments + baseWindows[i])
        }
        return result
    }

    // MARK: - Parsing with one repair retry

    private func parseWithRepair(_ raw: String) async throws -> SummaryJSON {
        if let json = Self.decodeSummary(raw) {
            return json
        }

        let repaired = try await provider.complete(system: Self.repairSystemPrompt, user: raw, options: options)
        if let json = Self.decodeSummary(repaired) {
            return json
        }

        let decodeError = Self.lastDecodeError(repaired)
        throw LayearError(
            code: .provider,
            message: "could not parse LLM output as valid JSON after one repair attempt: \(decodeError)",
            hint: "try a different llm model: layear config set llm.model <model>"
        )
    }

    /// Strips markdown code fences and leading/trailing prose by slicing
    /// from the first `{` to the last `}`, decodes as `SummaryJSON`, and
    /// coerces an unrecognised `type` to "other". Returns nil on any
    /// decode failure.
    static func decodeSummary(_ raw: String) -> SummaryJSON? {
        guard let data = extractJSONObject(from: raw).data(using: .utf8),
              let decoded = try? JSONDecoder().decode(SummaryJSON.self, from: data) else {
            return nil
        }
        guard Self.validTypes.contains(decoded.type) else {
            return SummaryJSON(type: "other", tldr: decoded.tldr, decisions: decoded.decisions, actionItems: decoded.actionItems, topics: decoded.topics)
        }
        return decoded
    }

    /// Re-runs the decode purely to capture a human-readable error for the
    /// final failure message (decodeSummary above discards it via `try?`).
    private static func lastDecodeError(_ raw: String) -> String {
        guard let data = extractJSONObject(from: raw).data(using: .utf8) else {
            return "output was not valid UTF-8 JSON"
        }
        do {
            _ = try JSONDecoder().decode(SummaryJSON.self, from: data)
            return "unknown decode error"
        } catch {
            return String(describing: error)
        }
    }

    static func extractJSONObject(from raw: String) -> String {
        guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start <= end else {
            return raw
        }
        return String(raw[start...end])
    }
}
