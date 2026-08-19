import Foundation
import GRDB

/// GRDB migrations for the layear state database.
enum Schema {
    static func migrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("001") { db in
            try db.execute(sql: """
                CREATE TABLE recording (
                  id INTEGER PRIMARY KEY,
                  apple_uuid TEXT NOT NULL UNIQUE,
                  title TEXT, recorded_at TEXT NOT NULL, duration_s REAL,
                  apple_path TEXT NOT NULL, folder TEXT,
                  file_size INTEGER, file_mtime TEXT,
                  first_seen_at TEXT NOT NULL, ready_at TEXT, tombstoned_at TEXT
                )
                """)
            try db.execute(sql: """
                CREATE TABLE stage_run (
                  id INTEGER PRIMARY KEY,
                  recording_id INTEGER NOT NULL REFERENCES recording(id),
                  stage TEXT NOT NULL, status TEXT NOT NULL, attempt INTEGER NOT NULL,
                  provider TEXT, input_hash TEXT, started_at TEXT, finished_at TEXT,
                  cost_usd REAL, pid INTEGER, error_code TEXT, error_message TEXT, artifact_path TEXT
                )
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_stage_attempt ON stage_run(recording_id, stage, attempt)
                """)
            try db.execute(sql: """
                CREATE VIRTUAL TABLE transcript_fts USING fts5(apple_uuid UNINDEXED, title, text)
                """)
            try db.execute(sql: """
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)
                """)
        }

        return migrator
    }
}
