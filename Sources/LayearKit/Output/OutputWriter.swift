import Foundation

/// Renders one markdown note plus one JSON sidecar per recording.
///
/// The sidecar is the source of truth: the markdown is a rendering of exactly
/// the data the sidecar carries, never the other way round.
public struct OutputWriter {
    public let notesDir: URL

    /// Timezone used for every local-time decision (folder/file naming, the
    /// frontmatter date offset, the untitled-memo fallback). Internal so tests
    /// can pin it; production always uses the current zone.
    let timeZone: TimeZone

    public init(notesDir: URL) {
        self.init(notesDir: notesDir, timeZone: .current)
    }

    init(notesDir: URL, timeZone: TimeZone) {
        self.notesDir = notesDir
        self.timeZone = timeZone
    }

    /// Paths are relative to `notesDir`.
    public struct Rendered: Sendable {
        public let notePath: String
        public let sidecarPath: String
    }

    // MARK: - Entry point

    /// - Parameter existingNotePath: pass the prior relative note path when
    ///   re-processing a recording, to rewrite in place at that path.
    public func write(
        meta: RecordingMetadata,
        transcript: Transcript,
        summary: SummaryJSON,
        sttProvider: String,
        llmProvider: String?,
        sttCostUSD: Double,
        llmCostUSD: Double,
        existingNotePath: String?
    ) throws -> Rendered {
        let notePath = try existingNotePath ?? resolveNotePath(for: meta)
        let sidecarPath = (notePath as NSString).deletingPathExtension + ".json"

        let noteURL = notesDir.appendingPathComponent(notePath)
        let sidecarURL = notesDir.appendingPathComponent(sidecarPath)

        let sidecarData = try encodeSidecar(
            meta: meta,
            transcript: transcript,
            summary: summary,
            sttCostUSD: sttCostUSD,
            llmCostUSD: llmCostUSD,
            notePath: notePath
        )
        let markdown = renderMarkdown(
            meta: meta,
            transcript: transcript,
            summary: summary,
            sttProvider: sttProvider,
            llmProvider: llmProvider
        )

        try FileManager.default.createDirectory(
            at: noteURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(markdown.utf8).write(to: noteURL, options: .atomic)
        try sidecarData.write(to: sidecarURL, options: .atomic)

        return Rendered(notePath: notePath, sidecarPath: sidecarPath)
    }

    // MARK: - Naming

    func resolveNotePath(for meta: RecordingMetadata) throws -> String {
        let year = format(meta.recordedAt, "yyyy")
        let day = format(meta.recordedAt, "yyyy-MM-dd")
        let base = slug(for: meta)

        var attempt = 1
        while true {
            let slug = attempt == 1 ? base : "\(base)-\(attempt)"
            let candidate = "\(year)/\(day) \(slug).md"
            let noteURL = notesDir.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: noteURL.path) { return candidate }
            // Occupied: it is ours to overwrite only if the sibling sidecar
            // names the same recording.
            let sidecarURL = noteURL.deletingPathExtension().appendingPathExtension("json")
            if let id = sidecarLayearID(at: sidecarURL), id == meta.appleUUID { return candidate }
            attempt += 1
        }
    }

    /// Slug from the title; falls back to `voice memo HHMM` for untitled memos.
    func slug(for meta: RecordingMetadata) -> String {
        if let cleaned = cleanedTitle(meta.title) {
            let body = slugBody(cleaned)
            if !body.isEmpty { return collapseWhitespace(String(body.prefix(60))) }
        }
        return "voice memo \(format(meta.recordedAt, "HHmm"))"
    }

    /// The title as shown to a reader, or the untitled fallback.
    func displayTitle(for meta: RecordingMetadata) -> String {
        if let cleaned = cleanedTitle(meta.title), !slugBody(cleaned).isEmpty { return cleaned }
        return "Voice memo, \(format(meta.recordedAt, "d MMM yyyy HH:mm"))"
    }

    /// Whitespace-collapsed title, or nil when the memo is effectively untitled
    /// (nil, blank, or an ISO8601 timestamp — Voice Memos names untitled
    /// recordings after their timestamp).
    private func cleanedTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let collapsed = collapseWhitespace(title)
        guard !collapsed.isEmpty else { return nil }
        guard !isISO8601Timestamp(collapsed) else { return nil }
        return collapsed
    }

    private func slugBody(_ cleaned: String) -> String {
        collapseWhitespace(
            String(cleaned.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " })
        )
    }

    private func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func isISO8601Timestamp(_ s: String) -> Bool {
        let optionSets: [ISO8601DateFormatter.Options] = [
            [.withInternetDateTime],
            [.withInternetDateTime, .withFractionalSeconds],
            [.withFullDate, .withFullTime, .withSpaceBetweenDateAndTime],
            [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime],
            [.withFullDate, .withTime, .withColonSeparatorInTime],
            [.withFullDate],
        ]
        for options in optionSets {
            let f = ISO8601DateFormatter()
            f.timeZone = timeZone
            f.formatOptions = options
            if f.date(from: s) != nil { return true }
        }
        return false
    }

    private func sidecarLayearID(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        struct IDOnly: Decodable {
            let layearID: String
            enum CodingKeys: String, CodingKey { case layearID = "layear_id" }
        }
        return try? JSONDecoder().decode(IDOnly.self, from: data).layearID
    }

    // MARK: - Markdown

    func renderMarkdown(
        meta: RecordingMetadata,
        transcript: Transcript,
        summary: SummaryJSON,
        sttProvider: String,
        llmProvider: String?
    ) -> String {
        let title = displayTitle(for: meta)

        var providers = "stt: \(yaml(sttProvider, flow: true))"
        if let llmProvider { providers += ", llm: \(yaml(llmProvider, flow: true))" }

        var lines: [String] = []
        lines.append("---")
        lines.append("layear_id: \(yaml(meta.appleUUID))")
        lines.append("title: \(yaml(title))")
        lines.append("date: \(yaml(iso8601Local(meta.recordedAt)))")
        lines.append("duration_s: \(Int(meta.durationS))")
        lines.append("source: voice-memos")
        if let folder = meta.folder { lines.append("folder: \(yaml(folder))") }
        lines.append("tags: [\(yaml(summary.type, flow: true))]")
        lines.append("providers: {\(providers)}")
        lines.append("schema_version: \"1\"")
        lines.append("---")
        lines.append("")
        lines.append("# \(title)")

        let tldr = summary.tldr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tldr.isEmpty {
            lines.append("")
            for line in tldr.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("> \(line)")
            }
        }

        if !summary.decisions.isEmpty {
            lines.append("")
            lines.append("## Decisions")
            for d in summary.decisions { lines.append("- \(d)") }
        }

        if !summary.actionItems.isEmpty {
            lines.append("")
            lines.append("## Action items")
            for item in summary.actionItems { lines.append(actionItemLine(item)) }
        }

        if !summary.topics.isEmpty {
            lines.append("")
            lines.append("## Notes")
            for t in summary.topics { lines.append("- \(t)") }
        }

        if !transcript.segments.isEmpty {
            lines.append("")
            lines.append("## Transcript")
            for seg in transcript.segments {
                lines.append("[\(timecode(seg.start))] \(seg.text)")
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private func actionItemLine(_ item: ActionItem) -> String {
        var line = "- [ ] \(item.text)"
        if let owner = item.owner, !owner.isEmpty { line += " — **\(owner)**" }
        if let due = item.due, !due.isEmpty { line += " (due \(due))" }
        return line
    }

    func timecode(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    /// Quotes YAML scalars that would otherwise be misread.
    private func yaml(_ s: String, flow: Bool = false) -> String {
        let specialStarts: Set<Character> = [
            "-", "?", ":", ",", "[", "]", "{", "}", "#", "&", "*",
            "!", "|", ">", "'", "\"", "%", "@", "`",
        ]
        var needsQuote =
            s.isEmpty
            || s.contains(":")
            || s.contains("#")
            || s.contains("\n")
            || s.first.map(specialStarts.contains) == true
            || s.first?.isWhitespace == true
            || s.last?.isWhitespace == true
        if flow {
            needsQuote = needsQuote || s.contains(where: { ",{}[]".contains($0) })
        }
        guard needsQuote else { return s }
        var escaped = ""
        for ch in s {
            switch ch {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(ch)
            }
        }
        return "\"\(escaped)\""
    }

    // MARK: - Sidecar

    private struct TranscriptPayload: Encodable {
        let provider: String
        let language: String
        let segments: [Segment]
    }

    /// Mirrors `ActionItem`'s keys, but writes `owner`/`due` as explicit nulls
    /// so the sidecar always carries the full key set (as `Segment.speaker`
    /// does). `ActionItem`'s synthesized Codable would omit them.
    private struct ActionItemPayload: Encodable {
        let item: ActionItem
        enum CodingKeys: String, CodingKey { case text, owner, due }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(item.text, forKey: .text)
            try c.encode(item.owner, forKey: .owner)
            try c.encode(item.due, forKey: .due)
        }
    }

    /// Mirrors `SummaryJSON`'s keys verbatim; exists only to carry
    /// `ActionItemPayload` instead of bare `ActionItem`.
    private struct SummaryPayload: Encodable {
        let summary: SummaryJSON
        enum CodingKeys: String, CodingKey {
            case type, tldr, decisions, actionItems = "action_items", topics
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(summary.type, forKey: .type)
            try c.encode(summary.tldr, forKey: .tldr)
            try c.encode(summary.decisions, forKey: .decisions)
            try c.encode(summary.actionItems.map(ActionItemPayload.init), forKey: .actionItems)
            try c.encode(summary.topics, forKey: .topics)
        }
    }

    private struct Costs: Encodable {
        let sttUSD: Double
        let llmUSD: Double
        enum CodingKeys: String, CodingKey { case sttUSD = "stt_usd", llmUSD = "llm_usd" }
    }

    private struct Sidecar: Encodable {
        let schemaVersion: String
        let layearID: String
        let title: String
        let recordedAt: String
        let durationS: Int
        let source: String
        let folder: String?
        let transcript: TranscriptPayload
        let summary: SummaryPayload
        let costs: Costs
        let generatedAt: String
        let notePath: String

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case layearID = "layear_id"
            case title
            case recordedAt = "recorded_at"
            case durationS = "duration_s"
            case source
            case folder
            case transcript
            case summary
            case costs
            case generatedAt = "generated_at"
            case notePath = "note_path"
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schemaVersion, forKey: .schemaVersion)
            try c.encode(layearID, forKey: .layearID)
            try c.encode(title, forKey: .title)
            try c.encode(recordedAt, forKey: .recordedAt)
            try c.encode(durationS, forKey: .durationS)
            try c.encode(source, forKey: .source)
            try c.encode(folder, forKey: .folder)  // explicit null when absent
            try c.encode(transcript, forKey: .transcript)
            try c.encode(summary, forKey: .summary)
            try c.encode(costs, forKey: .costs)
            try c.encode(generatedAt, forKey: .generatedAt)
            try c.encode(notePath, forKey: .notePath)
        }
    }

    private func encodeSidecar(
        meta: RecordingMetadata,
        transcript: Transcript,
        summary: SummaryJSON,
        sttCostUSD: Double,
        llmCostUSD: Double,
        notePath: String
    ) throws -> Data {
        let sidecar = Sidecar(
            schemaVersion: "1",
            layearID: meta.appleUUID,
            title: displayTitle(for: meta),
            recordedAt: iso8601Local(meta.recordedAt),
            durationS: Int(meta.durationS),
            source: "voice-memos",
            folder: meta.folder,
            transcript: TranscriptPayload(
                provider: transcript.provider,
                language: transcript.language,
                segments: transcript.segments
            ),
            summary: SummaryPayload(summary: summary),
            costs: Costs(sttUSD: sttCostUSD, llmUSD: llmCostUSD),
            generatedAt: iso8601Local(Date()),
            notePath: notePath
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try encoder.encode(sidecar) + Data("\n".utf8)
    }

    // MARK: - Dates

    func iso8601Local(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = timeZone
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }

    private func format(_ date: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = pattern
        return f.string(from: date)
    }
}
