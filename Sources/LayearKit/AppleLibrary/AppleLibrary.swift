import Foundation
import GRDB

/// Read-only access to Apple Voice Memos' `CloudRecordings.db`.
///
/// The live database is never opened directly: `fetchRecordings()` copies it
/// (plus any `-wal`/`-shm` sidecar files) to a private temp directory, reads
/// from that copy over a read-only GRDB connection, then deletes the copy.
/// This avoids interfering with Voice Memos and sidesteps WAL-mode locking
/// issues that occur when a second process opens the live db.
public struct AppleLibrary {
    public let recordingsDir: URL

    public init(recordingsDir: URL = LayearPaths.appleRecordingsDir) {
        self.recordingsDir = recordingsDir
    }

    /// Copies `CloudRecordings.db` (+ `-wal`/`-shm` when present) to a unique
    /// temp directory, opens the copy read-only via GRDB, reads
    /// `ZCLOUDRECORDING`, then deletes the copy — the live database is never
    /// opened or written. Result is sorted by `recordedAt` ascending.
    public func fetchRecordings() throws -> [RecordingMetadata] {
        let sourceDBURL = recordingsDir.appendingPathComponent("CloudRecordings.db")

        guard FileManager.default.fileExists(atPath: sourceDBURL.path) else {
            throw LayearError(
                code: .audio,
                message: "Voice Memos database not found at \(sourceDBURL.path)",
                hint: "layear doctor"
            )
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            throw LayearError(
                code: .audio,
                message: "Could not create temp directory for Voice Memos db copy: \(error.localizedDescription)",
                hint: "layear doctor"
            )
        }
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let copiedDBURL = tempDir.appendingPathComponent("CloudRecordings.db")
        do {
            try FileManager.default.copyItem(at: sourceDBURL, to: copiedDBURL)
            for suffix in ["-wal", "-shm"] {
                let sidecarSource = URL(fileURLWithPath: sourceDBURL.path + suffix)
                guard FileManager.default.fileExists(atPath: sidecarSource.path) else { continue }
                let sidecarDest = URL(fileURLWithPath: copiedDBURL.path + suffix)
                try FileManager.default.copyItem(at: sidecarSource, to: sidecarDest)
            }
        } catch {
            throw LayearError(
                code: .audio,
                message: "Could not copy Voice Memos database: \(error.localizedDescription)",
                hint: "layear doctor"
            )
        }

        let dbQueue: DatabaseQueue
        do {
            var cfg = Configuration()
            cfg.readonly = true
            dbQueue = try DatabaseQueue(path: copiedDBURL.path, configuration: cfg)
        } catch {
            throw LayearError(
                code: .audio,
                message: "Could not open Voice Memos database copy: \(error.localizedDescription)",
                hint: "layear doctor"
            )
        }

        do {
            let rows = try dbQueue.read { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT ZUNIQUEID, ZCUSTOMLABEL, ZDATE, ZDURATION, ZPATH FROM ZCLOUDRECORDING"
                )
            }

            var recordings: [RecordingMetadata] = []
            recordings.reserveCapacity(rows.count)

            for row in rows {
                guard
                    let uniqueID: String = row["ZUNIQUEID"],
                    let path: String = row["ZPATH"]
                else { continue }

                let coreDataEpochOffset: TimeInterval = 978_307_200
                let date: Double = row["ZDATE"] ?? 0
                let duration: Double = row["ZDURATION"] ?? 0
                let label: String? = row["ZCUSTOMLABEL"]

                recordings.append(
                    RecordingMetadata(
                        appleUUID: uniqueID,
                        title: label,
                        recordedAt: Date(timeIntervalSince1970: date + coreDataEpochOffset),
                        durationS: duration,
                        applePath: path,
                        // ZFOLDER resolution is deferred to a later packet.
                        folder: nil
                    )
                )
            }

            recordings.sort { $0.recordedAt < $1.recordedAt }
            return recordings
        } catch let error as LayearError {
            throw error
        } catch {
            throw LayearError(
                code: .audio,
                message: "Could not read ZCLOUDRECORDING from Voice Memos database: \(error.localizedDescription)",
                hint: "layear doctor"
            )
        }
    }

    /// Resolves a recording's on-disk audio file relative to `recordingsDir`.
    public func audioURL(for meta: RecordingMetadata) -> URL {
        recordingsDir.appendingPathComponent(meta.applePath)
    }
}
