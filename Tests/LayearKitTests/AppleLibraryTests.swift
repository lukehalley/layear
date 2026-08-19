import Foundation
import GRDB
import Testing
@testable import LayearKit

/// Builds a fixture `CloudRecordings.db` in a fresh temp directory and
/// returns the directory it lives in (i.e. what `AppleLibrary.recordingsDir`
/// should point at).
private func makeFixtureRecordingsDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let dbURL = dir.appendingPathComponent("CloudRecordings.db")
    let dbQueue = try DatabaseQueue(path: dbURL.path)

    try dbQueue.write { db in
        try db.execute(sql: """
            CREATE TABLE ZCLOUDRECORDING (
                Z_PK INTEGER PRIMARY KEY,
                ZUNIQUEID TEXT,
                ZCUSTOMLABEL TEXT,
                ZDATE REAL,
                ZDURATION REAL,
                ZPATH TEXT
            )
            """)

        // Normal row — recorded later.
        try db.execute(
            sql: "INSERT INTO ZCLOUDRECORDING (ZUNIQUEID, ZCUSTOMLABEL, ZDATE, ZDURATION, ZPATH) VALUES (?, ?, ?, ?, ?)",
            arguments: ["uuid-normal", "Team Sync", 700_000_000.0, 123.45, "recordings/normal.m4a"]
        )

        // NULL ZPATH — must be skipped.
        try db.execute(
            sql: "INSERT INTO ZCLOUDRECORDING (ZUNIQUEID, ZCUSTOMLABEL, ZDATE, ZDURATION, ZPATH) VALUES (?, ?, ?, ?, ?)",
            arguments: ["uuid-nullpath", "Broken", 700_000_100.0, 10.0, nil]
        )

        // Older row — recorded earlier, used to check ascending sort.
        try db.execute(
            sql: "INSERT INTO ZCLOUDRECORDING (ZUNIQUEID, ZCUSTOMLABEL, ZDATE, ZDURATION, ZPATH) VALUES (?, ?, ?, ?, ?)",
            arguments: ["uuid-older", "2024-01-01 09:00:00", 0.0, 5.0, "recordings/older.m4a"]
        )
    }

    return dir
}

@Test func fetchRecordingsSkipsNullPathAndSortsAscending() throws {
    let dir = try makeFixtureRecordingsDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let library = AppleLibrary(recordingsDir: dir)
    let recordings = try library.fetchRecordings()

    #expect(recordings.count == 2)
    #expect(recordings.map(\.appleUUID) == ["uuid-older", "uuid-normal"])
    #expect(recordings[0].recordedAt < recordings[1].recordedAt)
}

@Test func fetchRecordingsConvertsCoreDataEpochCorrectly() throws {
    let dir = try makeFixtureRecordingsDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let library = AppleLibrary(recordingsDir: dir)
    let recordings = try library.fetchRecordings()

    let normal = try #require(recordings.first { $0.appleUUID == "uuid-normal" })
    // Core Data epoch (2001-01-01T00:00:00Z) is 978307200s after the Unix epoch.
    #expect(normal.recordedAt == Date(timeIntervalSince1970: 700_000_000.0 + 978_307_200.0))
    #expect(normal.title == "Team Sync")
    #expect(normal.durationS == 123.45)
    #expect(normal.applePath == "recordings/normal.m4a")
    #expect(normal.folder == nil)
}

@Test func audioURLComposesRecordingsDirAndApplePath() throws {
    let dir = try makeFixtureRecordingsDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let library = AppleLibrary(recordingsDir: dir)
    let recordings = try library.fetchRecordings()
    let normal = try #require(recordings.first { $0.appleUUID == "uuid-normal" })

    let expected = dir.appendingPathComponent("recordings/normal.m4a")
    #expect(library.audioURL(for: normal) == expected)
}

@Test func fetchRecordingsWorksWithNoWalOrShmFiles() throws {
    let dir = try makeFixtureRecordingsDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let walPath = dir.appendingPathComponent("CloudRecordings.db-wal").path
    let shmPath = dir.appendingPathComponent("CloudRecordings.db-shm").path
    #expect(!FileManager.default.fileExists(atPath: walPath))
    #expect(!FileManager.default.fileExists(atPath: shmPath))

    let library = AppleLibrary(recordingsDir: dir)
    let recordings = try library.fetchRecordings()
    #expect(recordings.count == 2)
}

@Test func fetchRecordingsThrowsLayearErrorWhenDatabaseMissing() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let library = AppleLibrary(recordingsDir: dir)

    #expect(throws: LayearError.self) {
        try library.fetchRecordings()
    }
}
