import Foundation
import SQLite3
import Testing
@testable import LayearKit

// MARK: - Raw SQLite helpers
//
// The test target does not depend on GRDB directly (only LayearKit does), so
// these tests reach the db file through the system SQLite3 module instead —
// this lets tests inspect columns that aren't exposed through StateStore's
// public API (e.g. first_seen_at) and simulate a crashed prior process by
// inserting a 'running' stage_run row with an arbitrary pid, which
// StateStore's own API can't do (beginRun always stamps the live pid).

private func tempDBURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("layear-tests-\(UUID().uuidString)")
        .appendingPathComponent("state.db")
}

private func rawExec(dbPath: String, sql: String) {
    var db: OpaquePointer?
    sqlite3_open(dbPath, &db)
    defer { sqlite3_close(db) }
    var errMsg: UnsafeMutablePointer<CChar>?
    let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
    if rc != SQLITE_OK {
        let msg = errMsg.map { String(cString: $0) } ?? "unknown error"
        sqlite3_free(errMsg)
        Issue.record("rawExec failed: \(msg)\nsql: \(sql)")
    }
}

private func rawScalarText(dbPath: String, sql: String) -> String? {
    var db: OpaquePointer?
    sqlite3_open(dbPath, &db)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    guard let cString = sqlite3_column_text(stmt, 0) else { return nil }
    return String(cString: cString)
}

private func rawScalarInt(dbPath: String, sql: String) -> Int? {
    var db: OpaquePointer?
    sqlite3_open(dbPath, &db)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
    return Int(sqlite3_column_int64(stmt, 0))
}

// MARK: - Fixtures

private func makeMeta(uuid: String, title: String, recordedAt: Date = Date(timeIntervalSince1970: 1_700_000_000), path: String? = nil) -> RecordingMetadata {
    RecordingMetadata(appleUUID: uuid, title: title, recordedAt: recordedAt, durationS: 42, applePath: path ?? "/recordings/\(uuid).m4a", folder: nil)
}

// MARK: - upsert

@Test func upsertTwiceUpdatesTitleKeepsFirstSeenAtAndSingleRow() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let uuid = "uuid-upsert-1"

    try store.upsert([makeMeta(uuid: uuid, title: "Original title")])
    let firstSeenAt1 = rawScalarText(dbPath: dbURL.path, sql: "SELECT first_seen_at FROM recording WHERE apple_uuid = '\(uuid)'")
    let rowCount1 = rawScalarInt(dbPath: dbURL.path, sql: "SELECT COUNT(*) FROM recording")
    #expect(rowCount1 == 1)

    try store.upsert([makeMeta(uuid: uuid, title: "Updated title")])
    let rowCount2 = rawScalarInt(dbPath: dbURL.path, sql: "SELECT COUNT(*) FROM recording")
    let firstSeenAt2 = rawScalarText(dbPath: dbURL.path, sql: "SELECT first_seen_at FROM recording WHERE apple_uuid = '\(uuid)'")

    #expect(rowCount2 == 1)
    #expect(firstSeenAt1 == firstSeenAt2)

    let row = try #require(try store.recording(appleUUID: uuid))
    #expect(row.meta.title == "Updated title")
}

// MARK: - Stage flow

@Test func stageFlowSucceededTranscribeUnlocksSummariseOnly() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let uuid = "uuid-stage-flow"

    try store.upsert([makeMeta(uuid: uuid, title: "Standup")])
    try store.markReady(appleUUID: uuid)
    let recordingID = try #require(try store.recording(appleUUID: uuid)).id

    let runID = try store.beginRun(recordingID: recordingID, stage: .transcribe, provider: "local", inputHash: nil)
    let running = try #require(try store.currentRun(recordingID: recordingID, stage: .transcribe))
    #expect(running.status == .running)
    #expect(running.attempt == 1)

    try store.finishRun(id: runID, status: .succeeded, costUSD: 0.02)

    let summariseEligible = try store.eligible(stage: .summarise)
    #expect(summariseEligible.contains { $0.meta.appleUUID == uuid })

    let transcribeEligible = try store.eligible(stage: .transcribe)
    #expect(!transcribeEligible.contains { $0.meta.appleUUID == uuid })
}

// MARK: - Retry policy

@Test func providerErrorStaysEligibleUntilMaxAttemptsReached() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let uuid = "uuid-retry-provider"

    try store.upsert([makeMeta(uuid: uuid, title: "Retryable")])
    try store.markReady(appleUUID: uuid)
    let recordingID = try #require(try store.recording(appleUUID: uuid)).id

    for attempt in 1...2 {
        let runID = try store.beginRun(recordingID: recordingID, stage: .transcribe, provider: "local", inputHash: nil)
        try store.finishRun(id: runID, status: .failed, errorCode: "provider", errorMessage: "boom")
        let eligible = try store.eligible(stage: .transcribe, maxAttempts: 3)
        #expect(eligible.contains { $0.meta.appleUUID == uuid }, "attempt \(attempt) with error_code 'provider' should still be eligible")
    }

    // Third attempt reaches maxAttempts (3) and should no longer be eligible.
    let runID3 = try store.beginRun(recordingID: recordingID, stage: .transcribe, provider: "local", inputHash: nil)
    try store.finishRun(id: runID3, status: .failed, errorCode: "provider", errorMessage: "boom")
    let eligibleAfterThird = try store.eligible(stage: .transcribe, maxAttempts: 3)
    #expect(!eligibleAfterThird.contains { $0.meta.appleUUID == uuid })
}

@Test func audioErrorIsNeverEligibleForRetry() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let uuid = "uuid-retry-audio"

    try store.upsert([makeMeta(uuid: uuid, title: "Not retryable")])
    try store.markReady(appleUUID: uuid)
    let recordingID = try #require(try store.recording(appleUUID: uuid)).id

    let runID = try store.beginRun(recordingID: recordingID, stage: .transcribe, provider: "local", inputHash: nil)
    try store.finishRun(id: runID, status: .failed, errorCode: "audio", errorMessage: "unreadable file")

    let eligible = try store.eligible(stage: .transcribe, maxAttempts: 3)
    #expect(!eligible.contains { $0.meta.appleUUID == uuid })
}

// MARK: - Orphan recovery

@Test func orphanRecoveryFailsDeadPidRunsAndKeepsAlivePidRunning() throws {
    let dbURL = tempDBURL()
    var store: StateStore? = try StateStore(dbURL: dbURL)
    let uuid = "uuid-orphan"

    try store?.upsert([makeMeta(uuid: uuid, title: "Interrupted")])
    let recordingID = try #require(try store?.recording(appleUUID: uuid)).id

    // Release the StateStore's own connection before writing through a
    // separate raw connection, and before reopening as a fresh StateStore.
    store = nil

    rawExec(dbPath: dbURL.path, sql: """
        INSERT INTO stage_run (recording_id, stage, status, attempt, started_at, pid)
        VALUES (\(recordingID), 'transcribe', 'running', 1, '2024-01-01T00:00:00Z', 4000000)
        """)
    rawExec(dbPath: dbURL.path, sql: """
        INSERT INTO stage_run (recording_id, stage, status, attempt, started_at, pid)
        VALUES (\(recordingID), 'summarise', 'running', 1, '2024-01-01T00:00:00Z', \(Int64(getpid())))
        """)

    // Reopening triggers orphan recovery.
    let store2 = try StateStore(dbURL: dbURL)

    let deadPidState = try #require(try store2.currentRun(recordingID: recordingID, stage: .transcribe))
    #expect(deadPidState.status == .failed)
    #expect(deadPidState.errorCode == "interrupted")

    let alivePidState = try #require(try store2.currentRun(recordingID: recordingID, stage: .summarise))
    #expect(alivePidState.status == .running)
}

// MARK: - Tombstoning

@Test func markTombstonedExcludesRecordingFromEligible() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let liveUUID = "uuid-live"
    let goneUUID = "uuid-gone"

    try store.upsert([makeMeta(uuid: liveUUID, title: "Still there"), makeMeta(uuid: goneUUID, title: "Deleted from Apple")])
    try store.markReady(appleUUID: liveUUID)
    try store.markReady(appleUUID: goneUUID)

    try store.markTombstoned(missingFrom: [liveUUID])

    let eligible = try store.eligible(stage: .transcribe)
    #expect(eligible.contains { $0.meta.appleUUID == liveUUID })
    #expect(!eligible.contains { $0.meta.appleUUID == goneUUID })

    let goneRow = try #require(try store.recording(appleUUID: goneUUID))
    #expect(goneRow.tombstonedAt != nil)

    let liveRow = try #require(try store.recording(appleUUID: liveUUID))
    #expect(liveRow.tombstonedAt == nil)
}

// MARK: - FTS

@Test func indexTranscriptTwiceDedupesAndIsFTSSearchable() throws {
    let dbURL = tempDBURL()
    let store = try StateStore(dbURL: dbURL)
    let uuid = "uuid-fts"

    try store.indexTranscript(appleUUID: uuid, title: "Standup notes", text: "we discussed the quarterly roadmap")
    try store.indexTranscript(appleUUID: uuid, title: "Standup notes v2", text: "revised roadmap discussion")

    let rowCount = rawScalarInt(dbPath: dbURL.path, sql: "SELECT COUNT(*) FROM transcript_fts WHERE apple_uuid = '\(uuid)'")
    #expect(rowCount == 1)

    let matchedUUID = rawScalarText(dbPath: dbURL.path, sql: "SELECT apple_uuid FROM transcript_fts WHERE transcript_fts MATCH 'roadmap'")
    #expect(matchedUUID == uuid)

    let matchedTitle = rawScalarText(dbPath: dbURL.path, sql: "SELECT title FROM transcript_fts WHERE transcript_fts MATCH 'roadmap'")
    #expect(matchedTitle == "Standup notes v2")
}
