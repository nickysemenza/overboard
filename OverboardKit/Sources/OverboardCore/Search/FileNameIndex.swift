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
    /// Deletion-reconciliation sets for in-flight scans, keyed by `scanID`.
    /// Stored in `mmap`-backed arenas rather than SQLite's `temp` DB so an
    /// unchanged rescan writes zero bytes to disk and returns 100% of its peak
    /// pages to the OS as soon as the scan completes or is discarded.
    private var activeScans: [String: SeenPathSet] = [:]
    /// Whether persistent `file_entry` / `file_fts` mutations have landed since
    /// the last WAL truncation, so idle checkpoints skip untouched WALs.
    var hasUncheckpointedWrites = false

    static let writeBatchSize = 2000

    public init(url: URL? = nil) throws {
        self.database = try Self.makeDatabase(url: url)
        try Self.createSchema(in: self.database)
    }

    /// Starts one full-root or incremental scan. Seen paths live only in this
    /// actor's `mmap`-backed set: they are deletion-reconciliation state, not
    /// index data, and never turn an unchanged rescan into disk writes.
    public func beginScan(_ scanID: String) async throws {
        try Task.checkCancellation()
        self.activeScans[scanID] = SeenPathSet()
    }

    /// One transaction per chunk — the FSEvents refresh path and scans feed
    /// this in batches so SQLite and FTS5 amortize page and segment writes.
    /// When a scan ID is supplied, paths are also recorded in the scan's seen set.
    public func upsert(_ files: [IndexedFile], seenIn scanID: String? = nil) async throws {
        guard !files.isEmpty else { return }
        if let scanID {
            let seen = self.activeScans[scanID] ?? {
                let created = SeenPathSet()
                self.activeScans[scanID] = created
                return created
            }()
            for file in files {
                seen.insert(file.path)
            }
        }
        for offset in stride(from: 0, to: files.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let slice = Array(files[offset ..< min(offset + Self.writeBatchSize, files.count)])
            let didMutate = try await self.writeBatch(slice)
            if didMutate {
                self.hasUncheckpointedWrites = true
            }
        }
    }

    /// Applies mixed incremental mutations (descendant cleanups, subtree
    /// removals, and upserts) in one SQLite write transaction per chunk.
    /// Batching an FSEvents refresh pass here avoids per-file WAL/FTS5 write
    /// amplification (50–90 KB/file down to 1–3 KB/file).
    public func applyChanges(
        upserts: [IndexedFile] = [],
        removeSubtrees: [String] = [],
        removeDescendantsOf: [String] = []
    ) async throws {
        guard !upserts.isEmpty || !removeSubtrees.isEmpty || !removeDescendantsOf.isEmpty else { return }
        let normalizedDescendants = removeDescendantsOf.map(\.precomposedStringWithCanonicalMapping)
        let normalizedSubtrees = removeSubtrees.map(\.precomposedStringWithCanonicalMapping)
        let total = normalizedDescendants.count + normalizedSubtrees.count + upserts.count
        if total <= Self.writeBatchSize {
            try Task.checkCancellation()
            let didMutate = try await self.writeChanges(
                upserts: upserts,
                removeSubtrees: normalizedSubtrees,
                removeDescendantsOf: normalizedDescendants
            )
            if didMutate {
                self.hasUncheckpointedWrites = true
            }
            return
        }
        for offset in stride(from: 0, to: normalizedDescendants.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, normalizedDescendants.count)
            let slice = Array(normalizedDescendants[offset ..< end])
            if try await self.writeChanges(upserts: [], removeSubtrees: [], removeDescendantsOf: slice) {
                self.hasUncheckpointedWrites = true
            }
        }
        for offset in stride(from: 0, to: normalizedSubtrees.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, normalizedSubtrees.count)
            let slice = Array(normalizedSubtrees[offset ..< end])
            if try await self.writeChanges(upserts: [], removeSubtrees: slice, removeDescendantsOf: []) {
                self.hasUncheckpointedWrites = true
            }
        }
        for offset in stride(from: 0, to: upserts.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, upserts.count)
            if try await self.writeBatch(Array(upserts[offset ..< end])) {
                self.hasUncheckpointedWrites = true
            }
        }
    }

    private func writeBatch(_ files: [IndexedFile]) async throws -> Bool {
        try await self.writeChanges(upserts: files, removeSubtrees: [], removeDescendantsOf: [])
    }

    private func writeChanges(
        upserts: [IndexedFile],
        removeSubtrees: [String],
        removeDescendantsOf: [String]
    ) async throws -> Bool {
        try await self.database.write { db in
            let before = db.totalChangesCount
            try Self.deleteDescendants(of: removeDescendantsOf, in: db)
            try Self.deleteSubtrees(removeSubtrees, in: db)
            try Self.upsertRows(upserts, in: db)
            return db.totalChangesCount != before
        }
    }

    /// Deletes entries absent from a successful scan and then releases its
    /// seen-path arena. The generation column remains for on-disk schema
    /// compatibility, but deletion no longer requires rewriting unchanged rows
    /// or spilling temp tables to disk.
    public func finishScan(root: String, generation: String, under path: String? = nil) async throws {
        try Task.checkCancellation()
        let root = root.precomposedStringWithCanonicalMapping
        let path = path?.precomposedStringWithCanonicalMapping
        let seen = self.activeScans.removeValue(forKey: generation)
        defer { seen?.release() }
        if seen?.isIncomplete == true {
            try await self.releaseMemory()
            return
        }
        seen?.prepareForLookup()

        let deletedAny = try await self.database.write { db -> Bool in
            let cursor = if let path {
                // Seek the subtree's range on the path key ('0' sorts right
                // after '/'). `+root` keeps SQLite off the root index, which
                // would visit every row of a large root (all of ~) per refresh.
                try String.fetchCursor(
                    db,
                    sql: """
                    SELECT path FROM file_entry WHERE +root = ?
                    AND (path = ? OR (path >= ? AND path < ?))
                    """,
                    arguments: [root, path, path + "/", path + "0"]
                )
            } else {
                try String.fetchCursor(
                    db,
                    sql: "SELECT path FROM file_entry WHERE root = ?",
                    arguments: [root]
                )
            }
            var stalePaths: [String] = []
            while let existing = try cursor.next() {
                if seen?.contains(existing) != true {
                    stalePaths.append(existing)
                }
            }
            guard !stalePaths.isEmpty else { return false }
            let delete = try db.cachedStatement(sql: "DELETE FROM file_entry WHERE path = ?")
            for stale in stalePaths {
                try delete.execute(arguments: [stale])
            }
            return true
        }
        if deletedAny {
            self.hasUncheckpointedWrites = true
        }
        try await self.releaseMemory()
    }

    /// Abandons only the in-memory seen set. Persistent entries already read
    /// during a partial scan remain valid, and no deletion reconciliation runs.
    public func discardScan(_ scanID: String) async throws {
        self.activeScans.removeValue(forKey: scanID)?.release()
        try await self.releaseMemory()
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
        let didMutate = try await self.database.write { db -> Bool in
            let before = db.totalChangesCount
            let slots = Array(repeating: "?", count: roots.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM file_entry WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(roots.map(\.precomposedStringWithCanonicalMapping))
            )
            try db.execute(
                sql: "DELETE FROM scan_state WHERE root NOT IN (\(slots))",
                arguments: StatementArguments(roots.map(\.precomposedStringWithCanonicalMapping))
            )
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

private extension FileNameIndex {
    static func deleteDescendants(of paths: [String], in db: Database) throws {
        guard !paths.isEmpty else { return }
        let statement = try db.cachedStatement(
            sql: "DELETE FROM file_entry WHERE path >= ? AND path < ?"
        )
        for path in paths {
            try statement.execute(arguments: [path + "/", path + "0"])
        }
    }

    static func deleteSubtrees(_ paths: [String], in db: Database) throws {
        guard !paths.isEmpty else { return }
        let statement = try db.cachedStatement(
            sql: "DELETE FROM file_entry WHERE path = ? OR (path >= ? AND path < ?)"
        )
        for path in paths {
            try statement.execute(arguments: [path, path + "/", path + "0"])
        }
    }

    static func upsertRows(_ files: [IndexedFile], in db: Database) throws {
        guard !files.isEmpty else { return }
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
            try upsert.execute(arguments: [
                file.path, file.name, file.foldedName, file.foldedPath,
                file.root, file.generation, file.modifiedAt,
                file.availability.rawValue, file.isDirectory, file.location, file.isNoise,
            ])
        }
    }
}
