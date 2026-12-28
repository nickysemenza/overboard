import Foundation
import GRDB
import os

/// One scanned directory scope whose deletions should be reconciled against
/// the batch's `SeenPathSet` inside the same SQLite write transaction.
public struct FileIndexReconcileScope: Sendable, Equatable {
    public let root: String
    public let path: String

    public init(root: String, path: String) {
        self.root = root.precomposedStringWithCanonicalMapping
        self.path = path.precomposedStringWithCanonicalMapping
    }
}

/// Rebuildable, metadata-only database, separate from irreplaceable clipboard
/// history. Trigram retrieval runs in SQLite; Swift ranks only the candidates.
///
/// Every method reaches SQLite through GRDB's async API, so the actor is
/// released for the duration of each query rather than pinned to it — a
/// per-keystroke `search` no longer sits behind an FSEvents-driven `upsert`
/// batch. The actor remains because this package builds with
/// `NonisolatedNonsendingByDefault`: a nonisolated async method would run its
/// body on the caller's executor, which for the launcher is the main actor.
public actor FileNameIndex {
    let database: any DatabaseWriter
    /// Makes `search` visible in Instruments alongside the launcher's own
    /// instant/secondary-pass intervals (`LauncherViewModel`); zero-cost when
    /// no tracing session is attached.
    let searchSignposter = OSSignposter(subsystem: "com.nickysemenza.overboard", category: "Search")
    /// Deletion-reconciliation sets for in-flight scans, keyed by `scanID`.
    /// Stored in `mmap`-backed arenas rather than SQLite's `temp` DB so an
    /// unchanged rescan writes zero bytes to disk and returns 100% of its peak
    /// pages to the OS as soon as the scan completes or is discarded.
    var activeScans: [String: SeenPathSet] = [:]
    /// Whether persistent `file_entry` / `file_fts` mutations have landed since
    /// the last WAL truncation, so idle checkpoints skip untouched WALs.
    var hasUncheckpointedWrites = false

    static let writeBatchSize = 2000

    public init(url: URL? = nil) throws {
        self.database = try Self.makeDatabase(url: url)
        try Self.createSchema(in: self.database)
    }

    /// Replaces every file's last-opened date with Spotlight's latest answer.
    /// Paths Spotlight reports outside the index are ignored; files it no
    /// longer reports lose their date. Only rows whose value actually changed
    /// are written: this runs every 30 minutes, almost always against nearly
    /// identical data, and a blanket NULL-then-rewrite dirtied every row.
    public func setLastOpened(_ dates: [String: Date]) async throws {
        try Task.checkCancellation()
        let didMutate = try await self.database.write { db -> Bool in
            let before = db.totalChangesCount
            var current: [String: Date] = [:]
            let rows = try Row.fetchCursor(
                db, sql: "SELECT path, lastOpenedAt FROM file_entry WHERE lastOpenedAt IS NOT NULL"
            )
            while let row = try rows.next() {
                current[row["path"]] = row["lastOpenedAt"]
            }
            for path in current.keys where dates[path] == nil {
                try db.execute(sql: "UPDATE file_entry SET lastOpenedAt = NULL WHERE path = ?", arguments: [path])
            }
            for (path, date) in dates {
                // SQLite keeps milliseconds, so a stored date never equals the
                // original exactly; compare at the precision it round-trips.
                if let stored = current[path], abs(stored.timeIntervalSince(date)) < 0.001 {
                    continue
                }
                try db.execute(sql: "UPDATE file_entry SET lastOpenedAt = ? WHERE path = ?", arguments: [date, path])
            }
            return db.totalChangesCount != before
        }
        if didMutate {
            self.hasUncheckpointedWrites = true
            try await self.releaseMemory()
        }
    }

    /// Drops all entries and the scan history that vouched for them.
    public func reset() async throws {
        try Task.checkCancellation()
        for seen in self.activeScans.values {
            seen.release()
        }
        self.activeScans.removeAll()
        try await self.database.write { db in
            try db.execute(sql: "DELETE FROM file_entry")
            // Wipe any postings left behind by an uncompacted older schema
            // whose noise rows were indexed before the `isNoise = 0` trigger guard.
            try db.execute(sql: "INSERT INTO file_fts(file_fts) VALUES('delete-all')")
            try db.execute(sql: "DELETE FROM scan_state")
        }
        try await self.checkpointAndReleaseMemory()
    }

    public func retainRoots(_ roots: [String]) async throws {
        try Task.checkCancellation()
        let normalized = roots.map(\.precomposedStringWithCanonicalMapping)
        let didMutate = try await self.database.write { db -> Bool in
            let before = db.totalChangesCount
            let slots = Array(repeating: "?", count: normalized.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM file_entry WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(normalized)
            )
            try db.execute(
                sql: "DELETE FROM scan_state WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(normalized)
            )
            // When a nested root is added beneath an existing root, transfer
            // ownership of its existing entries so narrow metadata upserts
            // never need to rewrite the indexed `root` column.
            let deepestFirst = normalized.sorted { $0.utf8.count > $1.utf8.count }
            for child in deepestFirst {
                let ancestors = deepestFirst.filter { ancestor in
                    ancestor != child && child.utf8.count > ancestor.utf8.count
                        && child.utf8.starts(with: ancestor.utf8)
                        && child.utf8[child.utf8.index(child.utf8.startIndex, offsetBy: ancestor.utf8.count)]
                        == UInt8(ascii: "/")
                }
                for ancestor in ancestors {
                    try db.execute(
                        sql: """
                        UPDATE file_entry SET root = ?
                        WHERE +root = ? AND (path = ? OR (path >= ? AND path < ?))
                        """,
                        arguments: [child, ancestor, child, child + "/", child + "0"]
                    )
                }
            }
            return db.totalChangesCount != before
        }
        if didMutate {
            self.hasUncheckpointedWrites = true
        }
    }

    public func count() async throws -> Int {
        try await self.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_entry") ?? 0 }
    }

    public func remove(under path: String) async throws {
        try await self.applyChanges(removeSubtrees: [path])
    }
}
