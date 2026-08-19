import AVFoundation
import CryptoKit
import Foundation

/// Everything one `scan()` needs. `sync` and `watch` differ only in how often
/// they call `Pipeline.scan()`, never in what a scan does.
public struct PipelineDeps {
    public let library: AppleLibrary
    public let store: StateStore
    /// `nil` means no usable speech-to-text: the transcribe stage fails with
    /// `AppleSpeechProvider.unavailableError` rather than being skipped, so the
    /// operator sees why nothing happened.
    public let stt: (any TranscriptionProvider)?
    /// `nil` means no configured LLM: summarise fails with `auth` and render
    /// still writes a transcript-only note.
    public let llm: (any LLMProvider)?
    public let output: OutputWriter
    public let events: EventSink
    public let maxAttempts: Int
    /// Where per-recording stage artifacts live; one subdirectory per Apple uuid.
    public let artifactsDir: URL
    /// The language every recording is transcribed in — `stt.locale`, or the
    /// machine's locale when that is unset.
    public let sttLocale: Locale
    /// Domain words the provider should bias towards — `stt.keyterms`.
    public let sttKeyterms: [String]

    public init(
        library: AppleLibrary,
        store: StateStore,
        stt: (any TranscriptionProvider)?,
        llm: (any LLMProvider)?,
        output: OutputWriter,
        events: @escaping EventSink,
        maxAttempts: Int = 3,
        artifactsDir: URL = LayearPaths.artifactsDir,
        sttLocale: Locale = .current,
        sttKeyterms: [String] = []
    ) {
        self.library = library
        self.store = store
        self.stt = stt
        self.llm = llm
        self.output = output
        self.events = events
        self.maxAttempts = maxAttempts
        self.artifactsDir = artifactsDir
        self.sttLocale = sttLocale
        self.sttKeyterms = sttKeyterms
    }
}

/// `@unchecked` only because `ExitCode` (in Contracts.swift) predates strict
/// concurrency and is not declared `Sendable`; every stored property here is a
/// value type with no reference storage.
public struct ScanSummary: @unchecked Sendable {
    public let seen: Int
    public let ready: Int
    public let processed: Int
    public let failed: Int
    public let exitCode: ExitCode

    public init(seen: Int, ready: Int, processed: Int, failed: Int, exitCode: ExitCode) {
        self.seen = seen
        self.ready = ready
        self.processed = processed
        self.failed = failed
        self.exitCode = exitCode
    }
}

/// One pass over the library: discover, decide what is ready, then run every
/// eligible recording through transcribe → summarise → render.
///
/// A scan never throws. Every failure is recorded against the recording it
/// belongs to, emitted as an `error` event, and folded into the exit code, so
/// one bad recording cannot stop the rest.
public struct Pipeline {
    private let deps: PipelineDeps

    public init(deps: PipelineDeps) {
        self.deps = deps
    }

    /// Mutable per-scan bookkeeping. A class so the stage helpers can share it
    /// without inout across suspension points; never escapes `scan()`.
    private final class Tally {
        var seen = 0
        var ready = 0
        var rendered: Set<String> = []
        var failed: Set<String> = []
        var failureCodes: [String] = []
        var emittedMissingLLMError = false
    }

    private static let missingLLMError = LayearError(
        code: .auth,
        message: "no LLM provider configured",
        hint: "layear config set llm.provider anthropic && layear config set anthropic.api_key <key>"
    )

    private static let placeholderSummary = SummaryJSON(
        type: "other",
        tldr: "Not summarised — configure an LLM provider (layear agent providers).",
        decisions: [],
        actionItems: [],
        topics: []
    )

    // MARK: - Scan

    public func scan() async -> ScanSummary {
        let tally = Tally()
        deps.events(.scanStarted())

        // 1. Discover.
        let known: Set<String>
        do {
            known = Set(try deps.store.allRecordings().map(\.meta.appleUUID))
        } catch {
            return abort(error, tally: tally, fallback: .unexpected)
        }

        let metas: [RecordingMetadata]
        do {
            metas = try deps.library.fetchRecordings()
        } catch {
            return abort(error, tally: tally, fallback: .audio)
        }
        tally.seen = metas.count

        do {
            try deps.store.upsert(metas)
            try deps.store.markTombstoned(missingFrom: Set(metas.map(\.appleUUID)))
        } catch {
            return abort(error, tally: tally, fallback: .unexpected)
        }

        for meta in metas where !known.contains(meta.appleUUID) {
            deps.events(.recordingSeen(id: meta.appleUUID, title: meta.title))
        }

        // 2. Readiness.
        markReady(tally: tally)

        // 3-5. Stages.
        await transcribeStage(tally: tally)
        await summariseStage(tally: tally)
        renderStage(tally: tally)

        return finish(tally: tally, exitCode: exitCode(tally: tally))
    }

    private func abort(_ error: Error, tally: Tally, fallback: ExitCode) -> ScanSummary {
        let layear = Self.asLayearError(error, fallback: fallback)
        deps.events(.error(layear))
        return finish(tally: tally, exitCode: layear.code)
    }

    private func finish(tally: Tally, exitCode: ExitCode) -> ScanSummary {
        let counts = Event.Counts(
            seen: tally.seen,
            ready: tally.ready,
            processed: tally.rendered.count,
            failed: tally.failed.count
        )
        deps.events(.scanFinished(counts: counts))
        return ScanSummary(
            seen: counts.seen,
            ready: counts.ready,
            processed: counts.processed,
            failed: counts.failed,
            exitCode: exitCode
        )
    }

    // MARK: - Readiness

    /// A recording is ready when its file is present (not an iCloud
    /// placeholder), unchanged since the previous scan, and long enough to
    /// match the duration Voice Memos recorded for it.
    private func markReady(tally: Tally) {
        let rows = (try? deps.store.allRecordings()) ?? []
        for row in rows where row.readyAt == nil && row.tombstonedAt == nil {
            guard isReady(row) else { continue }
            try? deps.store.markReady(appleUUID: row.meta.appleUUID)
            tally.ready += 1
            deps.events(.recordingReady(id: row.meta.appleUUID))
        }
    }

    private func isReady(_ row: RecordingRow) -> Bool {
        let uuid = row.meta.appleUUID
        let url = deps.library.audioURL(for: row.meta)
        let fm = FileManager.default

        // Apple leaves `.<name>.icloud` next to a file that has been evicted to
        // iCloud; the real file may still appear to exist as a 0-byte stub.
        let placeholder = url
            .deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")

        guard fm.fileExists(atPath: url.path), !fm.fileExists(atPath: placeholder.path) else {
            try? deps.store.setFileState(appleUUID: uuid, size: nil, mtime: nil)
            return false
        }

        guard let attributes = try? fm.attributesOfItem(atPath: url.path) else {
            try? deps.store.setFileState(appleUUID: uuid, size: nil, mtime: nil)
            return false
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value
        let mtime = attributes[.modificationDate] as? Date

        // Read the previous scan's values, then overwrite them: "stable" means
        // unchanged since last scan, so a first sighting is never ready.
        let previous = (try? deps.store.fileState(appleUUID: uuid)) ?? nil
        try? deps.store.setFileState(appleUUID: uuid, size: size, mtime: mtime)

        guard let previous, let previousSize = previous.size, previousSize == size else { return false }
        guard Self.sameSecond(previous.mtime, mtime) else { return false }

        return durationLooksRight(url: url, expected: row.meta.durationS)
    }

    /// `file_mtime` round-trips through ISO8601 without fractional seconds, so
    /// the comparison has to be second-granular on both sides.
    private static func sameSecond(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return false }
        return DateCodec.string(lhs) == DateCodec.string(rhs)
    }

    /// Within 10% of the duration Voice Memos recorded. An unreadable file is
    /// simply not ready yet — a partially written file reads short or not at
    /// all, and will pass on a later scan.
    private func durationLooksRight(url: URL, expected: Double) -> Bool {
        guard expected > 0 else { return true }
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return false }
        let actual = Double(file.length) / rate
        return abs(actual - expected) <= expected * 0.1
    }

    // MARK: - Transcribe

    private func transcribeStage(tally: Tally) async {
        let rows = (try? deps.store.eligible(stage: .transcribe, maxAttempts: deps.maxAttempts)) ?? []
        for row in rows {
            await transcribe(row, tally: tally)
        }
    }

    private func transcribe(_ row: RecordingRow, tally: Tally) async {
        let uuid = row.meta.appleUUID

        guard let stt = deps.stt else {
            let error = AppleSpeechProvider.unavailableError
            deps.events(.stageStarted(id: uuid, stage: .transcribe, provider: "none"))
            guard let runID = begin(row: row, stage: .transcribe, provider: "none", inputHash: nil, tally: tally) else { return }
            try? deps.store.finishRun(id: runID, status: .failed, errorCode: "provider", errorMessage: error.message)
            deps.events(.stageFinished(id: uuid, stage: .transcribe, status: .failed, costUSD: nil))
            deps.events(.error(error))
            record(failure: "provider", uuid: uuid, tally: tally)
            return
        }

        deps.events(.stageStarted(id: uuid, stage: .transcribe, provider: stt.id))
        let hash = Self.sha256("\(uuid)|\(stt.id)")
        guard let runID = begin(row: row, stage: .transcribe, provider: stt.id, inputHash: hash, tally: tally) else { return }

        do {
            let prepared = try AudioPrep.prepare(deps.library.audioURL(for: row.meta), as: stt.preferredInput)
            defer { prepared.cleanup() }

            let request = TranscriptionRequest(
                audioURL: prepared.url,
                locale: deps.sttLocale,
                keyterms: deps.sttKeyterms,
                durationHint: row.meta.durationS
            )
            let transcript = try await stt.transcribe(request)

            let path = try writeArtifact(transcript, uuid: uuid, name: "transcript.json")
            try deps.store.indexTranscript(appleUUID: uuid, title: row.meta.title, text: transcript.plainText)
            try deps.store.finishRun(id: runID, status: .succeeded, costUSD: transcript.costUSD, artifactPath: path)
            deps.events(.stageFinished(id: uuid, stage: .transcribe, status: .succeeded, costUSD: transcript.costUSD))
        } catch {
            fail(runID: runID, uuid: uuid, stage: .transcribe, error: error, tally: tally)
        }
    }

    // MARK: - Summarise

    private func summariseStage(tally: Tally) async {
        for row in summariseCandidates() {
            await summarise(row, tally: tally)
        }
    }

    /// The store's own eligibility, plus recordings whose summarise failed with
    /// `auth` (no LLM configured at the time) now that one is configured — that
    /// error code is deliberately not retryable, so configuring a provider is
    /// what makes them eligible again.
    private func summariseCandidates() -> [RecordingRow] {
        let eligible = (try? deps.store.eligible(stage: .summarise, maxAttempts: deps.maxAttempts)) ?? []
        guard deps.llm != nil else { return eligible }

        let alreadyQueued = Set(eligible.map(\.id))
        let recovered = ((try? deps.store.allRecordings()) ?? []).filter { row in
            guard !alreadyQueued.contains(row.id), row.readyAt != nil, row.tombstonedAt == nil else { return false }
            guard Self.stage(row, .transcribe)?.status == .succeeded else { return false }
            guard let summarise = Self.stage(row, .summarise) else { return false }
            return summarise.status == .failed && summarise.errorCode == "auth"
        }
        guard !recovered.isEmpty else { return eligible }
        return (eligible + recovered).sorted { $0.meta.recordedAt < $1.meta.recordedAt }
    }

    private func summarise(_ row: RecordingRow, tally: Tally) async {
        let uuid = row.meta.appleUUID

        guard let llm = deps.llm else {
            deps.events(.stageStarted(id: uuid, stage: .summarise, provider: "none"))
            guard let runID = begin(row: row, stage: .summarise, provider: "none", inputHash: nil, tally: tally) else { return }
            try? deps.store.finishRun(
                id: runID,
                status: .failed,
                errorCode: "auth",
                errorMessage: Self.missingLLMError.message
            )
            deps.events(.stageFinished(id: uuid, stage: .summarise, status: .failed, costUSD: nil))
            if !tally.emittedMissingLLMError {
                deps.events(.error(Self.missingLLMError))
                tally.emittedMissingLLMError = true
            }
            record(failure: "auth", uuid: uuid, tally: tally)
            return
        }

        deps.events(.stageStarted(id: uuid, stage: .summarise, provider: llm.id))
        let hash = Self.sha256("\(uuid)|\(llm.id)")
        guard let runID = begin(row: row, stage: .summarise, provider: llm.id, inputHash: hash, tally: tally) else { return }

        do {
            let transcript = try loadTranscript(row)
            let summary = try await Summariser(provider: llm).summarise(meta: row.meta, transcript: transcript)
            let path = try writeArtifact(summary, uuid: uuid, name: "summary.json")
            // LLM cost tracking is a documented v0.1 gap: providers do not
            // report token usage back through `LLMProvider.complete`.
            try deps.store.finishRun(id: runID, status: .succeeded, costUSD: nil, artifactPath: path)
            deps.events(.stageFinished(id: uuid, stage: .summarise, status: .succeeded, costUSD: nil))
        } catch {
            fail(runID: runID, uuid: uuid, stage: .summarise, error: error, tally: tally)
        }
    }

    // MARK: - Render

    /// Render has its own eligibility rule, so a recording whose summarise is
    /// terminally failed still gets a transcript-only note, and a note already
    /// written gets rewritten when its summary is newer than it.
    private func renderStage(tally: Tally) {
        for row in (try? deps.store.allRecordings()) ?? [] {
            guard row.readyAt != nil, row.tombstonedAt == nil else { continue }
            guard Self.stage(row, .transcribe)?.status == .succeeded else { continue }

            let summariseState = Self.stage(row, .summarise)
            let renderState = Self.stage(row, .render)
            let renderSucceeded = renderState?.status == .succeeded

            let summary: SummaryJSON
            let llmProvider: String?

            if let summariseState, summariseState.status == .succeeded {
                if renderSucceeded, !Self.isNewer(summariseState, than: renderState) { continue }
                guard let loaded = loadSummary(summariseState) else { continue }
                summary = loaded
                llmProvider = deps.llm?.id
            } else if let summariseState, Self.isTerminal(summariseState, maxAttempts: deps.maxAttempts), !renderSucceeded {
                summary = Self.placeholderSummary
                llmProvider = nil
            } else {
                continue
            }

            render(row, summary: summary, llmProvider: llmProvider, existingNotePath: renderSucceeded ? renderState?.artifactPath : nil, tally: tally)
        }
    }

    private func render(
        _ row: RecordingRow,
        summary: SummaryJSON,
        llmProvider: String?,
        existingNotePath: String?,
        tally: Tally
    ) {
        let uuid = row.meta.appleUUID
        deps.events(.stageStarted(id: uuid, stage: .render, provider: nil))
        guard let runID = begin(row: row, stage: .render, provider: nil, inputHash: nil, tally: tally) else { return }

        do {
            let transcript = try loadTranscript(row)
            let rendered = try deps.output.write(
                meta: row.meta,
                transcript: transcript,
                summary: summary,
                sttProvider: transcript.provider,
                llmProvider: llmProvider,
                sttCostUSD: transcript.costUSD,
                llmCostUSD: 0,
                existingNotePath: existingNotePath
            )
            try deps.store.finishRun(id: runID, status: .succeeded, costUSD: nil, artifactPath: rendered.notePath)
            deps.events(.stageFinished(id: uuid, stage: .render, status: .succeeded, costUSD: nil))
            deps.events(.noteWritten(id: uuid, path: rendered.notePath))
            tally.rendered.insert(uuid)
        } catch {
            fail(runID: runID, uuid: uuid, stage: .render, error: error, tally: tally)
        }
    }

    /// Terminally failed: out of attempts, or failed for a reason retrying
    /// cannot fix (anything but `provider`/`interrupted`).
    private static func isTerminal(_ state: StageState, maxAttempts: Int) -> Bool {
        guard state.status == .failed else { return false }
        if state.attempt >= maxAttempts { return true }
        return !["provider", "interrupted"].contains(state.errorCode ?? "")
    }

    /// Whether the summary was produced after the note that carries it. A run
    /// with no `finished_at` counts as newer, so a note is rewritten rather
    /// than left stale.
    private static func isNewer(_ summarise: StageState, than render: StageState?) -> Bool {
        guard let renderFinished = render?.finishedAt else { return true }
        guard let summariseFinished = summarise.finishedAt else { return true }
        return summariseFinished > renderFinished
    }

    // MARK: - Stage-run plumbing

    private static func stage(_ row: RecordingRow, _ kind: StageKind) -> StageState? {
        row.stages.first { $0.stage == kind }
    }

    private func begin(row: RecordingRow, stage: StageKind, provider: String?, inputHash: String?, tally: Tally) -> Int64? {
        do {
            return try deps.store.beginRun(recordingID: row.id, stage: stage, provider: provider, inputHash: inputHash)
        } catch {
            let layear = Self.asLayearError(error, fallback: .unexpected)
            deps.events(.error(layear))
            deps.events(.stageFinished(id: row.meta.appleUUID, stage: stage, status: .failed, costUSD: nil))
            record(failure: layear.code.slug, uuid: row.meta.appleUUID, tally: tally)
            return nil
        }
    }

    private func fail(runID: Int64, uuid: String, stage: StageKind, error: Error, tally: Tally) {
        let layear = error as? LayearError
        let code = layear?.code.slug ?? "unexpected"
        let message = layear?.message ?? String(describing: error)
        try? deps.store.finishRun(id: runID, status: .failed, errorCode: code, errorMessage: message)
        deps.events(.stageFinished(id: uuid, stage: stage, status: .failed, costUSD: nil))
        deps.events(.error(layear ?? LayearError(code: .unexpected, message: message)))
        record(failure: code, uuid: uuid, tally: tally)
    }

    private func record(failure code: String, uuid: String, tally: Tally) {
        tally.failed.insert(uuid)
        tally.failureCodes.append(code)
    }

    private static func asLayearError(_ error: Error, fallback: ExitCode) -> LayearError {
        if let layear = error as? LayearError { return layear }
        return LayearError(code: fallback, message: String(describing: error))
    }

    // MARK: - Artifacts

    private func artifactURL(uuid: String, name: String) -> URL {
        deps.artifactsDir.appendingPathComponent(uuid, isDirectory: true).appendingPathComponent(name)
    }

    private func writeArtifact(_ value: some Encodable, uuid: String, name: String) throws -> String {
        let url = artifactURL(uuid: uuid, name: name)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            throw LayearError(
                code: .unexpected,
                message: "could not write \(name) for \(uuid): \(error.localizedDescription)"
            )
        }
        return url.path
    }

    private func loadTranscript(_ row: RecordingRow) throws -> Transcript {
        let run = try? deps.store.currentRun(recordingID: row.id, stage: .transcribe)
        guard let path = run?.artifactPath else {
            throw LayearError(code: .unexpected, message: "no transcript artifact recorded for \(row.meta.appleUUID)")
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return try JSONDecoder().decode(Transcript.self, from: data)
        } catch {
            throw LayearError(
                code: .unexpected,
                message: "could not read transcript artifact at \(path): \(error.localizedDescription)",
                hint: "delete the artifact and rerun to transcribe again"
            )
        }
    }

    private func loadSummary(_ state: StageState) -> SummaryJSON? {
        guard let path = state.artifactPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(SummaryJSON.self, from: data)
    }

    private static func sha256(_ input: String) -> String {
        SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Exit code

    private func exitCode(tally: Tally) -> ExitCode {
        let processed = tally.rendered.count
        let failed = tally.failed.count

        if failed == 0 { return processed > 0 ? .ok : .nothingToDo }
        if processed > 0 { return .partial }

        var frequency: [ExitCode: Int] = [:]
        for code in tally.failureCodes {
            frequency[Self.exitCode(forSlug: code), default: 0] += 1
        }
        let ranked = frequency.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return Self.tieBreak(lhs.key) < Self.tieBreak(rhs.key)
        }
        return ranked.first?.key ?? .unexpected
    }

    private static func exitCode(forSlug slug: String) -> ExitCode {
        switch slug {
        case "auth": .auth
        case "provider": .provider
        case "audio": .audio
        default: .unexpected
        }
    }

    /// Ties break toward `.provider` — the code most likely to be retryable, so
    /// the operator's next move is "run it again" rather than "go debug".
    private static func tieBreak(_ code: ExitCode) -> Int {
        switch code {
        case .provider: 0
        case .auth: 1
        case .audio: 2
        default: 3
        }
    }
}
