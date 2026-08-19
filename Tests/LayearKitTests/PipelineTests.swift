import AVFoundation
import Foundation
import GRDB
import Testing

@testable import LayearKit

// MARK: - Fakes

/// Canned transcription. `failure` makes every call throw instead, to exercise
/// the retryable-failure path without a network or the Speech framework.
private struct StubSTT: TranscriptionProvider {
    var id: String = "fake.stt"
    var isLocal: Bool = true
    var preferredInput: AudioInput = .original
    var failure: LayearError?

    static let text = """
        Right, quick standup. The parser landed this morning and the ingest job is green again. \
        Sam is taking the migration, Priya is reviewing the retry logic, and we agreed to hold \
        the release until the flaky integration test stops failing on CI.
        """

    func transcribe(_ req: TranscriptionRequest) async throws -> Transcript {
        if let failure { throw failure }
        return Transcript(
            provider: id,
            language: "en-US",
            segments: [
                Segment(start: 0, end: 6, text: Self.text),
                Segment(start: 6, end: 9, text: "That is everything from me."),
            ],
            costUSD: 0.02
        )
    }
}

/// Keeps the last request it was handed, so a test can assert what the
/// pipeline *asked for* rather than only what came back.
private final class RequestSpySTT: TranscriptionProvider, @unchecked Sendable {
    let id = "spy.stt"
    let isLocal = true
    let preferredInput: AudioInput = .original

    private let lock = NSLock()
    private var storage: TranscriptionRequest?

    var lastRequest: TranscriptionRequest? {
        lock.withLock { storage }
    }

    func transcribe(_ req: TranscriptionRequest) async throws -> Transcript {
        lock.withLock { storage = req }
        return Transcript(
            provider: id,
            language: "en-AU",
            segments: [Segment(start: 0, end: 1, text: "Noted.")],
            costUSD: 0
        )
    }
}

/// Canned summary JSON, valid on the first parse so no repair round-trip runs.
private struct StubLLM: LLMProvider {
    var id: String = "fake.llm"

    static let tldr = "Parser shipped; release held on a flaky test."

    func complete(system: String, user: String, options: LLMOptions) async throws -> String {
        """
        {"type":"meeting","tldr":"\(Self.tldr)","decisions":["hold the release"],
         "action_items":[{"text":"unflake the integration test","owner":"Priya","due":null}],
         "topics":["parser","ingest"]}
        """
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Event] = []

    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var names: [String] { events.map(\.event) }

    var sink: EventSink {
        { [self] event in
            lock.lock()
            storage.append(event)
            lock.unlock()
        }
    }

    /// Indices of `names` matching `wanted`, in order, or nil when one is missing.
    func containsInOrder(_ wanted: [String]) -> Bool {
        var remaining = wanted[...]
        for name in names where name == remaining.first {
            remaining = remaining.dropFirst()
        }
        return remaining.isEmpty
    }
}

// MARK: - Fixture

/// A temp Voice Memos library (fixture `CloudRecordings.db` + a real WAV), a
/// temp state db, a temp notes dir and a temp artifacts dir.
private struct Fixture {
    let root: URL
    let recordingsDir: URL
    let notesDir: URL
    let artifactsDir: URL
    let store: StateStore
    let library: AppleLibrary
    let output: OutputWriter
    let log: EventLog

    static let uuid = "uuid-standup"
    static let durationS: Double = 2

    /// `root` and `log` are injectable so a second fixture can be opened onto
    /// the same directory from inside a task, sharing only Sendable values.
    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), log: EventLog = EventLog()) throws {
        self.root = root
        self.log = log
        recordingsDir = root.appendingPathComponent("VoiceMemos")
        notesDir = root.appendingPathComponent("notes")
        artifactsDir = root.appendingPathComponent("artifacts")

        try FileManager.default.createDirectory(
            at: recordingsDir.appendingPathComponent("recordings"),
            withIntermediateDirectories: true
        )

        try Fixture.writeFixtureDB(at: recordingsDir.appendingPathComponent("CloudRecordings.db"))

        store = try StateStore(dbURL: root.appendingPathComponent("state/state.db"))
        library = AppleLibrary(recordingsDir: recordingsDir)
        output = OutputWriter(notesDir: notesDir)
    }

    var audioURL: URL { recordingsDir.appendingPathComponent("recordings/standup.wav") }

    func writeAudio() throws {
        try Fixture.writeWAV(at: audioURL, seconds: Fixture.durationS)
    }

    func pipeline(
        stt: (any TranscriptionProvider)? = StubSTT(),
        llm: (any LLMProvider)? = StubLLM(),
        sttLocale: Locale = .current,
        sttKeyterms: [String] = []
    ) -> Pipeline {
        Pipeline(
            deps: PipelineDeps(
                library: library,
                store: store,
                stt: stt,
                llm: llm,
                output: output,
                events: log.sink,
                maxAttempts: 3,
                artifactsDir: artifactsDir,
                sttLocale: sttLocale,
                sttKeyterms: sttKeyterms
            )
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    private static func writeFixtureDB(at url: URL) throws {
        let dbQueue = try DatabaseQueue(path: url.path)
        try dbQueue.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS ZCLOUDRECORDING (
                    Z_PK INTEGER PRIMARY KEY,
                    ZUNIQUEID TEXT,
                    ZCUSTOMLABEL TEXT,
                    ZDATE REAL,
                    ZDURATION REAL,
                    ZPATH TEXT
                )
                """)
            try db.execute(sql: "DELETE FROM ZCLOUDRECORDING")
            try db.execute(
                sql: "INSERT INTO ZCLOUDRECORDING (ZUNIQUEID, ZCUSTOMLABEL, ZDATE, ZDURATION, ZPATH) VALUES (?, ?, ?, ?, ?)",
                arguments: [uuid, "Team Standup", 700_000_000.0, durationS, "recordings/standup.wav"]
            )
        }
    }

    /// 16 kHz mono 16-bit silence — enough for `AVAudioFile` to report a
    /// duration, with no dependency on ffmpeg or a bundled asset.
    private static func writeWAV(at url: URL, seconds: Double) throws {
        let sampleRate = 16_000
        let frames = Int(Double(sampleRate) * seconds)
        let dataBytes = frames * 2

        var data = Data()
        func append(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }

        append("RIFF")
        append32(36 + dataBytes)
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)                    // PCM
        append16(1)                    // mono
        append32(sampleRate)
        append32(sampleRate * 2)       // byte rate
        append16(2)                    // block align
        append16(16)                   // bits per sample
        append("data")
        append32(dataBytes)
        data.append(Data(count: dataBytes))

        try data.write(to: url, options: .atomic)
    }
}

private func sidecarText(_ fixture: Fixture, notePath: String) throws -> String {
    let sidecar = fixture.notesDir.appendingPathComponent((notePath as NSString).deletingPathExtension + ".json")
    return try String(contentsOf: sidecar, encoding: .utf8)
}

private func notePath(_ fixture: Fixture) throws -> String {
    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    let render = try #require(row.stages.first { $0.stage == .render })
    return try #require(render.artifactPath)
}

// MARK: - Tests

/// `stt.locale` and `stt.keyterms` are only worth configuring if they survive
/// the trip from `Config` through `PipelineDeps` into the provider's request.
@Test func configuredLocaleAndKeytermsReachTheProvider() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let spy = RequestSpySTT()
    let pipeline = fixture.pipeline(
        stt: spy,
        sttLocale: Locale(identifier: "en-AU"),
        sttKeyterms: ["Deepgram", "layear"]
    )

    _ = await pipeline.scan()  // discovers only — a first sighting is never ready
    #expect(spy.lastRequest == nil)

    _ = await pipeline.scan()

    let request = try #require(spy.lastRequest)
    #expect(request.locale.identifier(.bcp47) == "en-AU")
    #expect(request.keyterms == ["Deepgram", "layear"])
    #expect(request.durationHint == Fixture.durationS)
}

@Test func stableRecordingIsProcessedEndToEndOnSecondScan() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let pipeline = fixture.pipeline()

    let first = await pipeline.scan()
    #expect(first.exitCode == .nothingToDo)
    #expect(first.seen == 1)
    #expect(first.ready == 0)

    let second = await pipeline.scan()
    #expect(second.processed == 1)
    #expect(second.failed == 0)
    #expect(second.ready == 1)
    #expect(second.exitCode == .ok)

    let transcriptArtifact = fixture.artifactsDir.appendingPathComponent("\(Fixture.uuid)/transcript.json")
    let summaryArtifact = fixture.artifactsDir.appendingPathComponent("\(Fixture.uuid)/summary.json")
    #expect(FileManager.default.fileExists(atPath: transcriptArtifact.path))
    #expect(FileManager.default.fileExists(atPath: summaryArtifact.path))

    let path = try notePath(fixture)
    #expect(FileManager.default.fileExists(atPath: fixture.notesDir.appendingPathComponent(path).path))
    let sidecar = try sidecarText(fixture, notePath: path)
    #expect(sidecar.contains(StubLLM.tldr))

    let note = try String(contentsOf: fixture.notesDir.appendingPathComponent(path), encoding: .utf8)
    #expect(note.contains(StubLLM.tldr))

    // Every stage recorded a succeeded run.
    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    #expect(row.stages.count == 3)
    #expect(row.stages.allSatisfy { $0.status == .succeeded })

    #expect(fixture.log.containsInOrder([
        "scan_started",
        "recording_seen",
        "scan_finished",
        "scan_started",
        "recording_ready",
        "stage_finished",
        "stage_finished",
        "stage_finished",
        "note_written",
        "scan_finished",
    ]))
    let finishedStatuses = fixture.log.events.filter { $0.event == "stage_finished" }.map(\.status)
    #expect(finishedStatuses == ["succeeded", "succeeded", "succeeded"])
    #expect(!fixture.log.names.contains("error"))
}

@Test func eventsSerialiseToOneJSONObjectPerLine() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    _ = await fixture.pipeline().scan()

    let lines = fixture.log.events.map { $0.jsonLine() }
    #expect(!lines.isEmpty)
    for line in lines {
        #expect(!line.contains("\n"))
        #expect(line.hasPrefix("{"))
        #expect(line.hasSuffix("}"))
        #expect(line.contains("\"schema_version\":\"1\""))
        #expect(line.contains("\"ts\":"))
    }
    // Keys are sorted, so the stream is byte-stable across runs.
    #expect(lines[0] == Event(ts: "2026-01-01T00:00:00Z", event: "scan_started").jsonLine()
        .replacingOccurrences(of: "2026-01-01T00:00:00Z", with: fixture.log.events[0].ts))
    let finished = try #require(lines.last)
    #expect(finished.contains("\"event\":\"scan_finished\""))
    #expect(finished.contains("\"counts\":"))
    // Absent payload fields are omitted, not encoded as null.
    #expect(!finished.contains("\"cost_usd\""))
}

@Test func missingLLMFailsSummariseAndStillWritesTranscriptOnlyNote() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let pipeline = fixture.pipeline(llm: nil)
    _ = await pipeline.scan()
    let summary = await pipeline.scan()

    #expect(summary.processed == 1)
    #expect(summary.failed == 1)
    #expect(summary.exitCode == .partial)

    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    let summariseRun = try #require(row.stages.first { $0.stage == .summarise })
    #expect(summariseRun.status == .failed)
    #expect(summariseRun.errorCode == "auth")
    #expect(row.stages.first { $0.stage == .render }?.status == .succeeded)

    let sidecar = try sidecarText(fixture, notePath: try notePath(fixture))
    #expect(sidecar.contains("Not summarised — configure an LLM provider (layear agent providers)."))

    // The `auth` error is reported once for the scan, not once per recording.
    let authErrors = fixture.log.events.filter { $0.event == "error" && $0.slug == "auth" }
    #expect(authErrors.count == 1)
    #expect(authErrors.first?.hint == "layear config set llm.provider anthropic && layear config set anthropic.api_key <key>")
}

@Test func recordingSeenForTheFirstTimeIsNotReady() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let summary = await fixture.pipeline().scan()

    #expect(summary.seen == 1)
    #expect(summary.ready == 0)
    #expect(summary.processed == 0)
    #expect(summary.exitCode == .nothingToDo)

    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    #expect(row.readyAt == nil)
    #expect(row.stages.isEmpty)
    #expect(!fixture.log.names.contains("recording_ready"))
    #expect(!fixture.log.names.contains("stage_started"))
}

@Test func icloudPlaceholderKeepsRecordingUnready() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let placeholder = fixture.recordingsDir.appendingPathComponent("recordings/.standup.wav.icloud")
    try Data("placeholder".utf8).write(to: placeholder)

    let pipeline = fixture.pipeline()
    _ = await pipeline.scan()
    let summary = await pipeline.scan()

    #expect(summary.ready == 0)
    #expect(summary.exitCode == .nothingToDo)
    #expect(try #require(try fixture.store.recording(appleUUID: Fixture.uuid)).readyAt == nil)
    #expect(!fixture.log.names.contains("recording_ready"))
}

@Test func providerFailureFailsTranscribeAndSetsProviderExitCode() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let stt = StubSTT(failure: LayearError(code: .provider, message: "deepgram is down", hint: "retry"))
    let pipeline = fixture.pipeline(stt: stt)
    _ = await pipeline.scan()
    let summary = await pipeline.scan()

    #expect(summary.processed == 0)
    #expect(summary.failed == 1)
    #expect(summary.exitCode == .provider)

    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    let transcribe = try #require(row.stages.first { $0.stage == .transcribe })
    #expect(transcribe.status == .failed)
    #expect(transcribe.errorCode == "provider")
    #expect(transcribe.attempt == 1)
    #expect(row.stages.count == 1)

    // `provider` is retryable, so the recording is queued again next scan.
    let eligible = try fixture.store.eligible(stage: .transcribe, maxAttempts: 3)
    #expect(eligible.map(\.meta.appleUUID) == [Fixture.uuid])

    #expect(fixture.log.events.contains { $0.event == "error" && $0.slug == "provider" })
}

@Test func configuringAnLLMLaterUpgradesTheNoteInPlace() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let withoutLLM = fixture.pipeline(llm: nil)
    _ = await withoutLLM.scan()
    _ = await withoutLLM.scan()

    let firstPath = try notePath(fixture)
    #expect(try sidecarText(fixture, notePath: firstPath).contains("Not summarised"))

    // finished_at has one-second resolution: a same-second rescan cannot tell
    // "summary is newer than the note" from "note is current".
    try await Task.sleep(nanoseconds: 1_100_000_000)

    let withLLM = fixture.pipeline(llm: StubLLM())
    let upgraded = await withLLM.scan()

    #expect(upgraded.processed == 1)
    #expect(upgraded.failed == 0)
    #expect(upgraded.exitCode == .ok)

    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    #expect(row.stages.first { $0.stage == .summarise }?.status == .succeeded)
    #expect(row.stages.first { $0.stage == .render }?.attempt == 2)

    let secondPath = try notePath(fixture)
    #expect(secondPath == firstPath)

    let sidecar = try sidecarText(fixture, notePath: secondPath)
    #expect(sidecar.contains(StubLLM.tldr))
    #expect(!sidecar.contains("Not summarised"))

    let note = try String(contentsOf: fixture.notesDir.appendingPathComponent(secondPath), encoding: .utf8)
    #expect(note.contains(StubLLM.tldr))

    // Nothing left to do on a third scan.
    let idle = await withLLM.scan()
    #expect(idle.processed == 0)
    #expect(idle.exitCode == .nothingToDo)
}

/// Polls `condition` until it holds, or gives up after `timeout`.
private func waitUntil(timeout: TimeInterval = 5, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// Serialized: these tests raise real signals, and a dispatch signal source is
/// process-wide — two daemons running at once would each catch the other's.
@Suite(.serialized)
struct WatchDaemonTests {

@Test func watchDaemonScansOnStartupThenStopsOnSIGINT() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    // The daemon (and everything it holds) is built inside the task, so only
    // Sendable values — the root URL and the event log — cross into it.
    let root = fixture.root
    let log = fixture.log
    let task = Task {
        let owned = try Fixture(root: root, log: log)
        try await WatchDaemon(
            pipeline: owned.pipeline(),
            recordingsDir: owned.recordingsDir,
            interval: 0.2,
            lockURL: root.appendingPathComponent("watch.lock")
        ).run()
    }

    // The startup scan plus at least one interval-driven scan.
    #expect(await waitUntil { log.names.filter { $0 == "scan_finished" }.count >= 2 })

    // Safe only because a completed scan proves `run()` already installed
    // SIG_IGN and its dispatch source.
    raise(SIGINT)
    try await task.value

    #expect(log.names.contains("recording_ready"))
    #expect(log.names.contains("note_written"))
    let row = try #require(try fixture.store.recording(appleUUID: Fixture.uuid))
    #expect(row.stages.allSatisfy { $0.status == .succeeded })

    // The lock is released on the way out, so the next daemon can take it.
    let next = WatchDaemon(
        pipeline: fixture.pipeline(),
        recordingsDir: fixture.recordingsDir,
        lockURL: fixture.root.appendingPathComponent("watch.lock")
    )
    let fd = try next.acquireLock()
    close(fd)
}

@Test func watchDaemonRescansWhenTheRecordingsDirectoryChanges() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    try fixture.writeAudio()

    let root = fixture.root
    let log = fixture.log
    // A 10-minute interval: any rescan inside this test came from the
    // filesystem source, not the timer.
    let task = Task {
        let owned = try Fixture(root: root, log: log)
        try await WatchDaemon(
            pipeline: owned.pipeline(),
            recordingsDir: owned.recordingsDir,
            interval: 600,
            lockURL: root.appendingPathComponent("watch.lock")
        ).run()
    }

    #expect(await waitUntil { log.names.filter { $0 == "scan_finished" }.count == 1 })

    try Data("touch".utf8).write(to: fixture.recordingsDir.appendingPathComponent("touch.txt"))

    // 2s debounce, so allow well past it.
    #expect(await waitUntil(timeout: 10) { log.names.filter { $0 == "scan_finished" }.count >= 2 })

    raise(SIGTERM)
    try await task.value
}

@Test func secondWatchDaemonCannotTakeTheLock() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let fixture = try Fixture()
    defer { fixture.cleanUp() }

    let lockURL = dir.appendingPathComponent("watch.lock")
    func daemon() -> WatchDaemon {
        WatchDaemon(
            pipeline: fixture.pipeline(),
            recordingsDir: fixture.recordingsDir,
            interval: 60,
            lockURL: lockURL
        )
    }

    let held = try daemon().acquireLock()
    defer { close(held) }

    #expect(String(decoding: try Data(contentsOf: lockURL), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "\(getpid())")

    var thrown: LayearError?
    do {
        let second = try daemon().acquireLock()
        close(second)
    } catch let error as LayearError {
        thrown = error
    }

    let error = try #require(thrown)
    #expect(error.code == .unexpected)
    #expect(error.message.contains("\(getpid())"))
    #expect(error.hint == "stop the other layear watch first")
}

}
