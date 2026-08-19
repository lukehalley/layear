import ArgumentParser
import Foundation
import LayearKit

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List known recordings and where each one got to"
    )

    @OptionGroup var options: GlobalOptions

    @Option(name: .customLong("limit"), help: "Maximum rows to return")
    var limit: Int = 50

    @Option(name: .customLong("cursor"), help: "Opaque cursor from a previous page's next_cursor")
    var cursor: String?

    // MARK: - Payload

    struct Stages: Encodable {
        let transcribe: String?
        let summarise: String?
        let render: String?
    }

    struct Row: Encodable {
        let layearID: String
        let title: String?
        let recordedAt: String
        let durationS: Int
        let state: String
        let stages: Stages
        let notePath: String?
        let costsUSD: Double?

        enum CodingKeys: String, CodingKey {
            case layearID = "layear_id"
            case title
            case recordedAt = "recorded_at"
            case durationS = "duration_s"
            case state
            case stages
            case notePath = "note_path"
            case costsUSD = "costs_usd"
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(layearID, forKey: .layearID)
            try c.encode(title, forKey: .title)
            try c.encode(recordedAt, forKey: .recordedAt)
            try c.encode(durationS, forKey: .durationS)
            try c.encode(state, forKey: .state)
            try c.encode(stages, forKey: .stages)
            try c.encode(notePath, forKey: .notePath)
            try c.encode(costsUSD, forKey: .costsUSD)
        }
    }

    struct Payload: Encodable {
        let recordings: [Row]
        let nextCursor: String?

        enum CodingKeys: String, CodingKey {
            case recordings
            case nextCursor = "next_cursor"
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(recordings, forKey: .recordings)
            try c.encode(nextCursor, forKey: .nextCursor)  // explicit null on the last page
        }
    }

    // MARK: - Run

    func run() throws {
        let emit = Emit(command: "list", options: options)
        try emit.run {
            guard limit > 0 else {
                throw LayearError(code: .usage, message: "--limit must be positive", hint: "layear list --limit 50")
            }
            let offset = try Self.decode(cursor: cursor)

            let config = try Config.load()
            let store = try StateStore()
            let notesDir = config.outputDirURL

            // Newest first: the memo you just recorded is the one you are
            // looking for. The cursor is an offset into that same ordering.
            let all = try store.allRecordings().reversed().map { $0 }
            guard offset <= all.count else {
                throw LayearError(code: .usage, message: "cursor is past the end of the list", hint: "layear list")
            }
            let page = Array(all[offset..<min(offset + limit, all.count)])
            let end = offset + page.count
            let next = end < all.count ? Self.encode(cursor: end) : nil

            let rows = page.map { Self.row(for: $0, notesDir: notesDir) }
            let payload = Payload(recordings: rows, nextCursor: next)

            emit.success(payload) { Self.render(rows, next: next) }
        }
    }

    // MARK: - Rows

    static func row(for recording: RecordingRow, notesDir: URL) -> Row {
        let stage = { (kind: StageKind) in recording.stages.first { $0.stage == kind } }
        let render = stage(.render)
        let notePath = render?.status == .succeeded ? render?.artifactPath : nil

        return Row(
            layearID: recording.meta.appleUUID,
            title: recording.meta.title,
            recordedAt: Runtime.iso8601(recording.meta.recordedAt),
            durationS: Int(recording.meta.durationS.rounded()),
            state: state(for: recording),
            stages: Stages(
                transcribe: stage(.transcribe)?.status.rawValue,
                summarise: stage(.summarise)?.status.rawValue,
                render: render?.status.rawValue
            ),
            notePath: notePath,
            costsUSD: notePath.flatMap { costs(sidecarFor: $0, notesDir: notesDir) }
        )
    }

    /// - Note: "stuck" is judged against `recorded_at` rather than the row's
    ///   `first_seen_at`, which `StateStore` does not expose. For an iCloud
    ///   download that never lands the two are within one scan of each other.
    static func state(for recording: RecordingRow) -> String {
        if recording.tombstonedAt != nil { return "gone" }

        if recording.readyAt == nil {
            let age = Date().timeIntervalSince(recording.meta.recordedAt)
            return age > 24 * 60 * 60 ? "stuck" : "waiting-icloud"
        }

        let stage = { (kind: StageKind) in recording.stages.first { $0.stage == kind } }
        if stage(.render)?.status == .succeeded { return "done" }
        if recording.stages.contains(where: { $0.status == .failed }) { return "failed" }
        if stage(.transcribe)?.status == .succeeded { return "transcribed" }
        return "queued"
    }

    /// Per-recording cost lives in the sidecar the render stage wrote; the
    /// state db only totals costs across every recording.
    private static func costs(sidecarFor notePath: String, notesDir: URL) -> Double? {
        struct Sidecar: Decodable {
            struct Costs: Decodable {
                let sttUSD: Double?
                let llmUSD: Double?
                enum CodingKeys: String, CodingKey { case sttUSD = "stt_usd", llmUSD = "llm_usd" }
            }
            let costs: Costs?
        }
        let sidecarPath = (notePath as NSString).deletingPathExtension + ".json"
        let url = notesDir.appendingPathComponent(sidecarPath)
        guard let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
              let costs = sidecar.costs
        else { return nil }
        return (costs.sttUSD ?? 0) + (costs.llmUSD ?? 0)
    }

    // MARK: - Cursor

    static func encode(cursor offset: Int) -> String {
        Data(String(offset).utf8).base64EncodedString()
    }

    static func decode(cursor: String?) throws -> Int {
        guard let cursor, !cursor.isEmpty else { return 0 }
        guard let data = Data(base64Encoded: cursor),
              let offset = Int(String(decoding: data, as: UTF8.self)),
              offset >= 0
        else {
            throw LayearError(
                code: .usage,
                message: "invalid cursor \"\(cursor)\"",
                hint: "pass the next_cursor from a previous layear list --json run, or omit --cursor"
            )
        }
        return offset
    }

    // MARK: - Human output

    private static func render(_ rows: [Row], next: String?) {
        guard !rows.isEmpty else {
            print("no recordings yet — run layear sync")
            return
        }

        let cells = rows.map { row -> [String] in
            [
                Runtime.shortID(row.layearID),
                Runtime.localDate(ISO8601DateFormatter().date(from: row.recordedAt) ?? Date(timeIntervalSince1970: 0)),
                Runtime.duration(Double(row.durationS)),
                row.state,
                row.title ?? "",
            ]
        }

        var widths = [Int](repeating: 0, count: 5)
        for row in cells {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) }
        }

        for row in cells {
            var line = ""
            for (i, cell) in row.enumerated() {
                if i == row.count - 1 {
                    line += cell
                } else {
                    line += cell.padding(toLength: widths[i], withPad: " ", startingAt: 0) + "  "
                }
            }
            while line.hasSuffix(" ") { line.removeLast() }
            print(line)
        }

        if let next {
            print("")
            print("more: layear list --cursor \(next)")
        }
    }
}
