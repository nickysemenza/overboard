import Foundation
import GRDB

// MARK: - Memory & WAL Maintenance

public extension FileNameIndex {
    /// Stamped into `PRAGMA user_version`. Bumping it makes every existing
    /// index run `compactIfNeeded()` once more on its next open; a freshly
    /// created index is stamped immediately since it has nothing to reclaim.
    ///
    /// - 1: compacted FTS segments bloated by scans that rewrote every row.
    /// - 2: rebuilt `file_fts` without noise rows (see `migrateTriggers`).
    internal static let maintenanceVersion = 2

    /// Hands idle page-cache and statement-cache memory back to the OS without
    /// forcing a WAL checkpoint. Safe to call after every incremental scan
    /// without amplifying disk writes during a burst.
    func releaseMemory() async throws {
        try await self.database.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA shrink_memory")
            db.releaseMemory()
        }
        (self.database as? DatabasePool)?.releaseMemoryEventually()
    }

    /// Checkpoints and truncates the WAL, then hands idle page-cache and
    /// statement-cache memory back to the OS. Called after full scans, resets,
    /// compaction, and once bursts settle to idle — never per incremental
    /// subfolder scan. Keeps `hasUncheckpointedWrites` set when an active
    /// reader blocks truncation so a later idle pass finishes it.
    func checkpointAndReleaseMemory() async throws {
        // Clear before suspending so concurrent writes landing during the
        // checkpoint stay marked dirty; restore if truncation was blocked.
        self.hasUncheckpointedWrites = false
        let truncated = try await self.database.writeWithoutTransaction { db -> Bool in
            let row = try? Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            let busy: Int = row?[0] ?? 1
            let logFrames: Int = row?[1] ?? 0
            let checkpointed: Int = row?[2] ?? 0
            try db.execute(sql: "PRAGMA shrink_memory")
            db.releaseMemory()
            return busy == 0 && (logFrames <= 0 || checkpointed >= logFrames)
        }
        if !truncated {
            self.hasUncheckpointedWrites = true
        }
        (self.database as? DatabasePool)?.releaseMemoryEventually()
    }

    /// Truncates the WAL once an active burst has settled to idle, skipping
    /// untouched WALs during quiet periods.
    func checkpointIfNeededWhenIdle() async throws {
        guard self.hasUncheckpointedWrites else { return }
        try await self.checkpointAndReleaseMemory()
    }

    /// One-shot maintenance for an index written by an older build. Refills
    /// `file_fts` from the clean rows only — the triggers now keep noise out,
    /// but an older index still holds every noise row's trigrams. FTS5's own
    /// `'rebuild'` can't be used: on an external-content table it re-reads
    /// every `file_entry` row, noise included. The refill also drops deleted
    /// postings that older scans left behind by rewriting every row (FTS5
    /// keeps those until a merge, which is why `VACUUM` alone reclaims
    /// nothing); `'optimize'` then merges the fresh segments into one.
    /// Stamps `user_version` so it never runs twice; returns whether it ran.
    /// Run before any scan holds the connection.
    func compactIfNeeded() async throws -> Bool {
        // VACUUM can't run inside a transaction, hence `writeWithoutTransaction`.
        let compacted = try await self.database.writeWithoutTransaction { db in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            let pageCount = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let freelistCount = try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
            let bloated = pageCount >= 1000 && freelistCount * 10 >= pageCount
            guard version < Self.maintenanceVersion || bloated else { return false }
            try db.inTransaction {
                try db.execute(sql: "INSERT INTO file_fts(file_fts) VALUES('delete-all')")
                try db.execute(sql: """
                INSERT INTO file_fts(rowid, foldedName, foldedPath)
                SELECT rowid, foldedName, foldedPath FROM file_entry WHERE isNoise = 0
                """)
                try db.execute(sql: "INSERT INTO file_fts(file_fts) VALUES('optimize')")
                return .commit
            }
            try db.execute(sql: "VACUUM")
            try db.execute(sql: "PRAGMA user_version = \(Self.maintenanceVersion)")
            return true
        }
        if compacted {
            try await self.checkpointAndReleaseMemory()
        }
        return compacted
    }
}
