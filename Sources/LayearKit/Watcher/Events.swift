import Foundation

/// One line of the NDJSON event stream.
///
/// Every field except `schema_version`, `ts` and `event` is optional and is
/// omitted from the JSON when absent, so a consumer can switch on `event` and
/// only look for the keys that event carries.
public struct Event: Encodable, Sendable {
    public let schemaVersion = "1"
    public let ts: String
    public let event: String

    public let id: String?
    public let title: String?
    public let stage: String?
    public let status: String?
    public let provider: String?
    public let costUSD: Double?
    public let path: String?
    public let counts: Counts?

    public let code: Int32?
    public let slug: String?
    public let message: String?
    public let hint: String?

    public struct Counts: Encodable, Sendable {
        public let seen: Int
        public let ready: Int
        public let processed: Int
        public let failed: Int

        public init(seen: Int, ready: Int, processed: Int, failed: Int) {
            self.seen = seen
            self.ready = ready
            self.processed = processed
            self.failed = failed
        }
    }

    public init(
        ts: String? = nil,
        event: String,
        id: String? = nil,
        title: String? = nil,
        stage: String? = nil,
        status: String? = nil,
        provider: String? = nil,
        costUSD: Double? = nil,
        path: String? = nil,
        counts: Counts? = nil,
        code: Int32? = nil,
        slug: String? = nil,
        message: String? = nil,
        hint: String? = nil
    ) {
        self.ts = ts ?? DateCodec.string(Date())
        self.event = event
        self.id = id
        self.title = title
        self.stage = stage
        self.status = status
        self.provider = provider
        self.costUSD = costUSD
        self.path = path
        self.counts = counts
        self.code = code
        self.slug = slug
        self.message = message
        self.hint = hint
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case ts
        case event
        case id
        case title
        case stage
        case status
        case provider
        case costUSD = "cost_usd"
        case path
        case counts
        case code
        case slug
        case message
        case hint
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(ts, forKey: .ts)
        try c.encode(event, forKey: .event)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(stage, forKey: .stage)
        try c.encodeIfPresent(status, forKey: .status)
        try c.encodeIfPresent(provider, forKey: .provider)
        try c.encodeIfPresent(costUSD, forKey: .costUSD)
        try c.encodeIfPresent(path, forKey: .path)
        try c.encodeIfPresent(counts, forKey: .counts)
        try c.encodeIfPresent(code, forKey: .code)
        try c.encodeIfPresent(slug, forKey: .slug)
        try c.encodeIfPresent(message, forKey: .message)
        try c.encodeIfPresent(hint, forKey: .hint)
    }

    /// The event as a single NDJSON line, without its trailing newline.
    ///
    /// Keys are sorted: `JSONEncoder` otherwise emits them in an order that
    /// varies run to run, which makes a diff of two event streams useless.
    /// Encoding an `Event` cannot fail — every field is a plain scalar — so a
    /// failure here degrades to a minimal hand-built object rather than
    /// throwing into the caller's hot path.
    public func jsonLine() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let line = String(data: data, encoding: .utf8) else {
            return #"{"schema_version":"1","event":"\#(event)"}"#
        }
        return line
    }

    // MARK: - Factories

    public static func scanStarted() -> Event {
        Event(event: "scan_started")
    }

    public static func scanFinished(counts: Counts) -> Event {
        Event(event: "scan_finished", counts: counts)
    }

    public static func recordingSeen(id: String, title: String?) -> Event {
        Event(event: "recording_seen", id: id, title: title)
    }

    public static func recordingReady(id: String) -> Event {
        Event(event: "recording_ready", id: id)
    }

    public static func stageStarted(id: String, stage: StageKind, provider: String?) -> Event {
        Event(event: "stage_started", id: id, stage: stage.rawValue, provider: provider)
    }

    public static func stageFinished(id: String, stage: StageKind, status: StageStatus, costUSD: Double?) -> Event {
        Event(event: "stage_finished", id: id, stage: stage.rawValue, status: status.rawValue, costUSD: costUSD)
    }

    public static func noteWritten(id: String, path: String) -> Event {
        Event(event: "note_written", id: id, path: path)
    }

    public static func error(_ error: LayearError) -> Event {
        Event(
            event: "error",
            code: error.code.rawValue,
            slug: error.code.slug,
            message: error.message,
            hint: error.hint
        )
    }
}

/// Where a pipeline sends its events. Called synchronously, in order.
public typealias EventSink = @Sendable (Event) -> Void
