import Foundation
import GRDB
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// ISO8601 date encoding used for every date column in the state db.
/// A single shared formatter, fractional seconds OFF.
enum DateCodec {
    // ISO8601DateFormatter's mutable state is only written once, at
    // construction, before the formatter is ever shared; `string(from:)` and
    // `date(from:)` do not mutate it afterwards, so concurrent read-only use
    // from multiple threads is safe.
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime] // fractional seconds OFF
        return f
    }()

    static func string(_ date: Date) -> String {
        formatter.string(from: date)
    }

    static func date(_ string: String) -> Date? {
        formatter.date(from: string)
    }
}

public struct StageState: Sendable {
    public let stage: StageKind
    public let status: StageStatus
    public let attempt: Int
    public let errorCode: String?
    public let artifactPath: String?
    public let finishedAt: Date?

    public init(stage: StageKind, status: StageStatus, attempt: Int, errorCode: String?, artifactPath: String?, finishedAt: Date? = nil) {
        self.stage = stage
        self.status = status
        self.attempt = attempt
        self.errorCode = errorCode
        self.artifactPath = artifactPath
        self.finishedAt = finishedAt
    }
}

public struct RecordingRow: Sendable {
    public let id: Int64
    public let meta: RecordingMetadata
    public let readyAt: Date?
    public let tombstonedAt: Date?
    public let stages: [StageState] // current (highest-attempt) run per stage

    public init(id: Int64, meta: RecordingMetadata, readyAt: Date?, tombstonedAt: Date?, stages: [StageState]) {
        self.id = id
        self.meta = meta
        self.readyAt = readyAt
        self.tombstonedAt = tombstonedAt
        self.stages = stages
    }
}

public final class StateStore {
    private let dbQueue: DatabaseQueue

    /// Creates the state dir, opens/migrates the db, then recovers orphans:
    /// any 'running' stage_run whose pid is not alive (kill(pid, 0) != 0) becomes
    /// status 'failed', error_code 'interrupted'.
    public init(dbURL: URL = LayearPaths.stateDBURL) throws {
        let dir = dbURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw LayearError(code: .unexpected, message: "Could not create state dir at \(dir.path): \(error)")
        }

        var configuration = Configuration()
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
        }

        let queue: DatabaseQueue
        do {
            queue = try DatabaseQueue(path: dbURL.path, configuration: configuration)
        } catch {
            throw LayearError(code: .unexpected, message: "Could not open state db at \(dbURL.path): \(error)")
        }

        do {
            try Schema.migrator().migrate(queue)
        } catch {
            throw LayearError(code: .unexpected, message: "Could not migrate state db at \(dbURL.path): \(error)")
        }

        self.dbQueue = queue
        try recoverOrphans()
    }

    // MARK: - Orphan recovery

    private func recoverOrphans() throws {
        try dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, pid FROM stage_run WHERE status = ?", arguments: [StageStatus.running.rawValue])
            for row in rows {
                let id: Int64 = row["id"]
                let pid: Int64? = row["pid"]
                guard let pid else { continue }
                if kill(pid_t(pid), 0) != 0 {
                    try db.execute(
                        sql: "UPDATE stage_run SET status = ?, error_code = ?, finished_at = ? WHERE id = ?",
                        arguments: [StageStatus.failed.rawValue, "interrupted", DateCodec.string(Date()), id]
                    )
                }
            }
        }
    }

    // MARK: - Row parsing

    private func parseRecordingRow(_ row: Row) -> (id: Int64, meta: RecordingMetadata, readyAt: Date?, tombstonedAt: Date?) {
        let id: Int64 = row["id"]
        let appleUUID: String = row["apple_uuid"]
        let title: String? = row["title"]
        let recordedAtStr: String = row["recorded_at"]
        let durationS: Double? = row["duration_s"]
        let applePath: String = row["apple_path"]
        let folder: String? = row["folder"]
        let readyAtStr: String? = row["ready_at"]
        let tombstonedAtStr: String? = row["tombstoned_at"]

        let meta = RecordingMetadata(
            appleUUID: appleUUID,
            title: title,
            recordedAt: DateCodec.date(recordedAtStr) ?? Date(timeIntervalSince1970: 0),
            durationS: durationS ?? 0,
            applePath: applePath,
            folder: folder
        )
        return (id, meta, readyAtStr.flatMap(DateCodec.date), tombstonedAtStr.flatMap(DateCodec.date))
    }

    private func parseStageState(_ row: Row) -> StageState {
        let stageRaw: String = row["stage"]
        let statusRaw: String = row["status"]
        let attempt: Int = row["attempt"]
        let errorCode: String? = row["error_code"]
        let artifactPath: String? = row["artifact_path"]
        let finishedAtStr: String? = row["finished_at"]
        return StageState(
            stage: StageKind(rawValue: stageRaw) ?? .transcribe,
            status: StageStatus(rawValue: statusRaw) ?? .failed,
            attempt: attempt,
            errorCode: errorCode,
            artifactPath: artifactPath,
            finishedAt: finishedAtStr.flatMap(DateCodec.date)
        )
    }

    /// Current (highest-attempt) run per stage, in StageKind.allCases order, for one recording.
    /// Must be called from inside a dbQueue closure.
    private func currentStages(recordingID: Int64, db: Database) throws -> [StageState] {
        var result: [StageState] = []
        for stage in StageKind.allCases {
            if let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM stage_run WHERE recording_id = ? AND stage = ? ORDER BY attempt DESC LIMIT 1",
                arguments: [recordingID, stage.rawValue]
            ) {
                result.append(parseStageState(row))
            }
        }
        return result
    }

    private func makeRecordingRow(from row: Row, db: Database) throws -> RecordingRow {
        let parsed = parseRecordingRow(row)
        let stages = try currentStages(recordingID: parsed.id, db: db)
        return RecordingRow(id: parsed.id, meta: parsed.meta, readyAt: parsed.readyAt, tombstonedAt: parsed.tombstonedAt, stages: stages)
    }

    // MARK: - Recordings

    public func upsert(_ metas: [RecordingMetadata]) throws {
        try dbQueue.write { db in
            let now = DateCodec.string(Date())
            for meta in metas {
                let existingID = try Int64.fetchOne(db, sql: "SELECT id FROM recording WHERE apple_uuid = ?", arguments: [meta.appleUUID])
                if let existingID {
                    try db.execute(
                        sql: "UPDATE recording SET title = ?, apple_path = ?, duration_s = ? WHERE id = ?",
                        arguments: [meta.title, meta.applePath, meta.durationS, existingID]
                    )
                } else {
                    try db.execute(
                        sql: """
                            INSERT INTO recording
                              (apple_uuid, title, recorded_at, duration_s, apple_path, folder, first_seen_at)
                            VALUES (?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            meta.appleUUID, meta.title, DateCodec.string(meta.recordedAt), meta.durationS,
                            meta.applePath, meta.folder, now,
                        ]
                    )
                }
            }
        }
    }

    public func setFileState(appleUUID: String, size: Int64?, mtime: Date?) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE recording SET file_size = ?, file_mtime = ? WHERE apple_uuid = ?",
                arguments: [size, mtime.map(DateCodec.string), appleUUID]
            )
        }
    }

    /// The (size, mtime) recorded by the last `setFileState` for this recording.
    /// `nil` when the recording is unknown; `(nil, nil)` when it has never had
    /// a file state written. Readiness detection compares against this.
    public func fileState(appleUUID: String) throws -> (size: Int64?, mtime: Date?)? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT file_size, file_mtime FROM recording WHERE apple_uuid = ?",
                arguments: [appleUUID]
            ) else { return nil }
            let size: Int64? = row["file_size"]
            let mtimeStr: String? = row["file_mtime"]
            return (size, mtimeStr.flatMap(DateCodec.date))
        }
    }

    public func markReady(appleUUID: String) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: "UPDATE recording SET ready_at = ? WHERE apple_uuid = ? AND ready_at IS NULL",
                arguments: [DateCodec.string(Date()), appleUUID]
            )
        }
    }

    public func markTombstoned(missingFrom liveUUIDs: Set<String>) throws {
        try dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, apple_uuid FROM recording WHERE tombstoned_at IS NULL")
            let now = DateCodec.string(Date())
            for row in rows {
                let id: Int64 = row["id"]
                let appleUUID: String = row["apple_uuid"]
                if !liveUUIDs.contains(appleUUID) {
                    try db.execute(sql: "UPDATE recording SET tombstoned_at = ? WHERE id = ?", arguments: [now, id])
                }
            }
        }
    }

    public func allRecordings() throws -> [RecordingRow] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM recording ORDER BY recorded_at ASC")
            return try rows.map { try makeRecordingRow(from: $0, db: db) }
        }
    }

    public func recording(appleUUID: String) throws -> RecordingRow? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM recording WHERE apple_uuid = ?", arguments: [appleUUID]) else {
                return nil
            }
            return try makeRecordingRow(from: row, db: db)
        }
    }

    // MARK: - Stage runs

    public func currentRun(recordingID: Int64, stage: StageKind) throws -> StageState? {
        try dbQueue.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM stage_run WHERE recording_id = ? AND stage = ? ORDER BY attempt DESC LIMIT 1",
                arguments: [recordingID, stage.rawValue]
            ) else { return nil }
            return parseStageState(row)
        }
    }

    private static func previousStage(_ stage: StageKind) -> StageKind? {
        guard let idx = StageKind.allCases.firstIndex(of: stage), idx > 0 else { return nil }
        return StageKind.allCases[idx - 1]
    }

    /// Next work: ready, non-tombstoned recordings where the previous stage (per StageKind.allCases order;
    /// 'transcribe' has no previous) has a succeeded current run, and THIS stage's current run is
    /// absent, or failed with attempt < maxAttempts and error_code in ('provider','interrupted').
    /// Ordered recorded_at ascending.
    public func eligible(stage: StageKind, maxAttempts: Int = 3) throws -> [RecordingRow] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT * FROM recording WHERE ready_at IS NOT NULL AND tombstoned_at IS NULL ORDER BY recorded_at ASC"
            )
            var result: [RecordingRow] = []
            for row in rows {
                let parsed = parseRecordingRow(row)

                if let previous = Self.previousStage(stage) {
                    let previousRun = try Row.fetchOne(
                        db,
                        sql: "SELECT * FROM stage_run WHERE recording_id = ? AND stage = ? ORDER BY attempt DESC LIMIT 1",
                        arguments: [parsed.id, previous.rawValue]
                    ).map(parseStageState)
                    guard previousRun?.status == .succeeded else { continue }
                }

                let current = try Row.fetchOne(
                    db,
                    sql: "SELECT * FROM stage_run WHERE recording_id = ? AND stage = ? ORDER BY attempt DESC LIMIT 1",
                    arguments: [parsed.id, stage.rawValue]
                ).map(parseStageState)

                let isEligible: Bool
                if let current {
                    isEligible = current.status == .failed
                        && current.attempt < maxAttempts
                        && ["provider", "interrupted"].contains(current.errorCode ?? "")
                } else {
                    isEligible = true
                }

                if isEligible {
                    let stages = try currentStages(recordingID: parsed.id, db: db)
                    result.append(RecordingRow(id: parsed.id, meta: parsed.meta, readyAt: parsed.readyAt, tombstonedAt: parsed.tombstonedAt, stages: stages))
                }
            }
            return result
        }
    }

    /// Inserts a 'running' row with attempt = (current max attempt for that recording+stage) + 1,
    /// started_at = now, pid = getpid(). Returns the row id.
    public func beginRun(recordingID: Int64, stage: StageKind, provider: String?, inputHash: String?) throws -> Int64 {
        try dbQueue.write { db in
            let maxAttempt = try Int.fetchOne(
                db,
                sql: "SELECT MAX(attempt) FROM stage_run WHERE recording_id = ? AND stage = ?",
                arguments: [recordingID, stage.rawValue]
            ) ?? 0
            let attempt = maxAttempt + 1
            try db.execute(
                sql: """
                    INSERT INTO stage_run
                      (recording_id, stage, status, attempt, provider, input_hash, started_at, pid)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    recordingID, stage.rawValue, StageStatus.running.rawValue, attempt,
                    provider, inputHash, DateCodec.string(Date()), Int64(getpid()),
                ]
            )
            return db.lastInsertedRowID
        }
    }

    public func finishRun(
        id: Int64,
        status: StageStatus,
        costUSD: Double? = nil,
        errorCode: String? = nil,
        errorMessage: String? = nil,
        artifactPath: String? = nil
    ) throws {
        try dbQueue.write { db in
            try db.execute(
                sql: """
                    UPDATE stage_run
                    SET status = ?, finished_at = ?, cost_usd = ?, error_code = ?, error_message = ?, artifact_path = ?
                    WHERE id = ?
                    """,
                arguments: [status.rawValue, DateCodec.string(Date()), costUSD, errorCode, errorMessage, artifactPath, id]
            )
        }
    }

    public func hasSucceeded(recordingID: Int64, stage: StageKind) throws -> Bool {
        try currentRun(recordingID: recordingID, stage: stage)?.status == .succeeded
    }

    // MARK: - FTS

    public func indexTranscript(appleUUID: String, title: String?, text: String) throws {
        try dbQueue.write { db in
            try db.execute(sql: "DELETE FROM transcript_fts WHERE apple_uuid = ?", arguments: [appleUUID])
            try db.execute(
                sql: "INSERT INTO transcript_fts (apple_uuid, title, text) VALUES (?, ?, ?)",
                arguments: [appleUUID, title, text]
            )
        }
    }

    // MARK: - Costs

    public func totalCosts() throws -> Double {
        try dbQueue.read { db in
            try Double.fetchOne(db, sql: "SELECT COALESCE(SUM(cost_usd), 0) FROM stage_run") ?? 0
        }
    }
}
