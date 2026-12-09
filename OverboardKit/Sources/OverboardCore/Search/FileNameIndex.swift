import Foundation
import GRDB
import os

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

    public init(url: URL? = nil) throws {
        self.database = try Self.makeDatabase(url: url)
        try Self.createSchema(in: self.database)
    }

    /// Starts one full-root or incremental scan. Seen paths live only on this
    /// SQLite connection: they are deletion-reconciliation state, not index
    /// data, and must never turn an unchanged rescan into persistent writes.
    public func beginScan(_ scanID: String) async throws {
        try Task.checkCancellation()
        try await self.database.write { db in
            try db.execute(sql: "DELETE FROM temp.file_scan_seen WHERE scanID = ?", arguments: [scanID])
        }
    }

    /// One transaction for the whole batch — the FSEvents refresh path feeds
    /// this in chunks and a per-row transaction would fsync each one. When a
    /// scan ID is supplied, paths are also recorded in the temporary seen set.
    public func upsert(_ files: [IndexedFile], seenIn scanID: String? = nil) async throws {
        for offset in stride(from: 0, to: files.count, by: 400) {
            try Task.checkCancellation()
            try await self.writeBatch(Array(files[offset ..< min(offset + 400, files.count)]), seenIn: scanID)
        }
    }

    private func writeBatch(_ files: [IndexedFile], seenIn scanID: String?) async throws {
        try await self.database.write { db in
            let seen = try db.cachedStatement(
                sql: "INSERT OR IGNORE INTO temp.file_scan_seen (scanID, path) VALUES (?, ?)"
            )
            let upsert = try db.cachedStatement(sql: """
            INSERT INTO file_entry (
                path, name, foldedName, foldedPath, root, generation,
                modifiedAt, availability, isDirectory, location, isNoise
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET
                name = excluded.name,
                foldedName = excluded.foldedName,
                foldedPath = excluded.foldedPath,
                root = excluded.root,
                generation = excluded.generation,
                modifiedAt = excluded.modifiedAt,
                availability = excluded.availability,
                isDirectory = excluded.isDirectory,
                location = excluded.location,
                isNoise = excluded.isNoise
            WHERE file_entry.name IS NOT excluded.name
               OR file_entry.foldedName IS NOT excluded.foldedName
               OR file_entry.foldedPath IS NOT excluded.foldedPath
               OR file_entry.root IS NOT excluded.root
               OR file_entry.modifiedAt IS NOT excluded.modifiedAt
               OR file_entry.availability IS NOT excluded.availability
               OR file_entry.isDirectory IS NOT excluded.isDirectory
               OR file_entry.location IS NOT excluded.location
               OR file_entry.isNoise IS NOT excluded.isNoise
            """)
            for file in files {
                if let scanID {
                    try seen.execute(arguments: [scanID, file.path])
                }
                try upsert.execute(arguments: [
                    file.path, file.name, file.foldedName, file.foldedPath,
                    file.root, file.generation, file.modifiedAt,
                    file.availability.rawValue, file.isDirectory, file.location, file.isNoise,
                ])
            }
        }
    }

    /// Deletes entries absent from a successful scan and then releases its
    /// temporary path set. The generation column remains for on-disk schema
    /// compatibility, but deletion no longer requires rewriting it on every
    /// unchanged row.
    public func finishScan(root: String, generation: String, under path: String? = nil) async throws {
        try Task.checkCancellation()
        let root = root.precomposedStringWithCanonicalMapping
        let path = path?.precomposedStringWithCanonicalMapping
        try await self.database.write { db in
            if let path {
                // Seek the subtree's range on the path key ('0' sorts right
                // after '/'). `+root` keeps SQLite off the root index, which
                // would visit every row of a large root (all of ~) per refresh.
                try db.execute(
                    sql: """
                    DELETE FROM file_entry WHERE +root = ?
                    AND (path = ? OR (path >= ? AND path < ?))
                    AND NOT EXISTS (
                        SELECT 1 FROM temp.file_scan_seen
                        WHERE scanID = ? AND file_scan_seen.path = file_entry.path
                    )
                    """,
                    arguments: [root, path, path + "/", path + "0", generation]
                )
            } else {
                try db.execute(
                    sql: """
                    DELETE FROM file_entry WHERE root = ? AND NOT EXISTS (
                        SELECT 1 FROM temp.file_scan_seen
                        WHERE scanID = ? AND file_scan_seen.path = file_entry.path
                    )
                    """,
                    arguments: [root, generation]
                )
            }
            try db.execute(
                sql: "DELETE FROM temp.file_scan_seen WHERE scanID = ?",
                arguments: [generation]
            )
        }
        try await self.shrinkMemory()
    }

    /// Abandons only the temporary seen set. Persistent entries already read
    /// during a partial scan remain valid, and no deletion reconciliation runs.
    public func discardScan(_ scanID: String) async throws {
        try await self.database.write { db in
            try db.execute(sql: "DELETE FROM temp.file_scan_seen WHERE scanID = ?", arguments: [scanID])
        }
        try await self.shrinkMemory()
    }

    /// Hands idle page-cache and statement-cache memory back to the OS after
    /// bulk work, and closes idle WAL reader connections. Runs outside the
    /// write's transaction, once its pages are clean.
    private func shrinkMemory() async throws {
        try await self.database.writeWithoutTransaction { db in
            _ = try? db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            try db.execute(sql: "PRAGMA shrink_memory")
            db.releaseMemory()
        }
        (self.database as? DatabasePool)?.releaseMemoryEventually()
    }

    /// Replaces every file's last-opened date with Spotlight's latest answer.
    /// Paths Spotlight reports outside the index are ignored; files it no
    /// longer reports lose their date. Only rows whose value actually changed
    /// are written: this runs every 30 minutes, almost always against nearly
    /// identical data, and a blanket NULL-then-rewrite dirtied every row.
    public func setLastOpened(_ dates: [String: Date]) async throws {
        try Task.checkCancellation()
        try await self.database.write { db in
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
        }
        try await self.shrinkMemory()
    }

    /// Drops all entries and the scan history that vouched for them.
    public func reset() async throws {
        try Task.checkCancellation()
        try await self.database.write { db in
            try db.execute(sql: "DELETE FROM file_entry")
            // Wipe any postings left behind by an uncompacted older schema
            // whose noise rows were indexed before the `isNoise = 0` trigger guard.
            try db.execute(sql: "INSERT INTO file_fts(file_fts) VALUES('delete-all')")
            try db.execute(sql: "DELETE FROM scan_state")
        }
        try await self.shrinkMemory()
    }

    public func retainRoots(_ roots: [String]) async throws {
        try Task.checkCancellation()
        try await self.database.write { db in
            let slots = Array(repeating: "?", count: roots.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM file_entry WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(roots.map(\.precomposedStringWithCanonicalMapping))
            )
            try db.execute(
                sql: "DELETE FROM scan_state WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(roots.map(\.precomposedStringWithCanonicalMapping))
            )
        }
    }

    public func count() async throws -> Int {
        try await self.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_entry") ?? 0 }
    }

    public func remove(under path: String) async throws {
        try Task.checkCancellation()
        let path = path.precomposedStringWithCanonicalMapping
        try await self.database.write { db in
            try db.execute(sql: "DELETE FROM file_entry WHERE path = ? OR (path >= ? AND path < ?)",
                           arguments: [path, path + "/", path + "0"])
        }
    }
}

// MARK: - Maintenance

extension FileNameIndex {
    /// Stamped into `PRAGMA user_version`. Bumping it makes every existing
    /// index run `compactIfNeeded()` once more on its next open; a freshly
    /// created index is stamped immediately since it has nothing to reclaim.
    ///
    /// - 1: compacted FTS segments bloated by scans that rewrote every row.
    /// - 2: rebuilt `file_fts` without noise rows (see `migrateTriggers`).
    static let maintenanceVersion = 2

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
    public func compactIfNeeded() async throws -> Bool {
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
            try await self.shrinkMemory()
        }
        return compacted
    }
}
