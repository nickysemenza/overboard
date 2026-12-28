import Foundation
import GRDB

// MARK: - Scans & Batched Writes

public extension FileNameIndex {
    /// Starts one full-root or incremental scan. Seen paths live only in this
    /// actor's `mmap`-backed set: they are deletion-reconciliation state, not
    /// index data, and never turn an unchanged rescan into disk writes.
    func beginScan(_ scanID: String) async throws {
        try Task.checkCancellation()
        self.activeScans[scanID] = SeenPathSet()
    }

    /// One transaction per chunk — the FSEvents refresh path and scans feed
    /// this in batches so SQLite and FTS5 amortize page and segment writes.
    /// When a scan ID is supplied, paths are also recorded in the scan's seen set.
    func upsert(_ files: [IndexedFile], seenIn scanID: String? = nil) async throws {
        guard !files.isEmpty else { return }
        if let scanID {
            self.recordSeenPaths(files.map(\.path), in: scanID)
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
    /// removals, subtree deletion reconciliation, and upserts) in one SQLite
    /// write transaction per chunk. Batching an FSEvents refresh pass here
    /// avoids per-file and per-directory WAL/FTS5 write amplification.
    /// Returns `false` only if `reconcileSubtrees` could not be reconciled
    /// because the scan's `SeenPathSet` ran out of memory.
    @discardableResult
    func applyChanges(
        upserts: [IndexedFile] = [],
        removeSubtrees: [String] = [],
        removeDescendantsOf: [String] = [],
        seenIn scanID: String? = nil,
        seenPaths: [String] = [],
        reconcileSubtrees: [FileIndexReconcileScope] = [],
        invalidateScanStateRoots: [String] = []
    ) async throws -> Bool {
        guard !upserts.isEmpty || !removeSubtrees.isEmpty
            || !removeDescendantsOf.isEmpty || !reconcileSubtrees.isEmpty
            || !invalidateScanStateRoots.isEmpty
        else { return true }
        if let scanID, !seenPaths.isEmpty {
            self.recordSeenPaths(seenPaths, in: scanID)
        }
        let normalizedDescendants = removeDescendantsOf.map(\.precomposedStringWithCanonicalMapping)
        let normalizedSubtrees = removeSubtrees.map(\.precomposedStringWithCanonicalMapping)
        let normalizedInvalidations = invalidateScanStateRoots.map(\.precomposedStringWithCanonicalMapping)
        let seen = scanID.flatMap { self.activeScans[$0] }
        let reconcileIncomplete = !reconcileSubtrees.isEmpty && seen?.isIncomplete == true
        let scopesToReconcile = reconcileIncomplete ? [] : reconcileSubtrees
        if !scopesToReconcile.isEmpty {
            seen?.prepareForLookup()
        }
        let batch = FileIndexChangeBatch(
            upserts: upserts,
            removeSubtrees: normalizedSubtrees,
            removeDescendantsOf: normalizedDescendants,
            reconcileSubtrees: scopesToReconcile,
            seen: seen,
            invalidateScanStateRoots: normalizedInvalidations
        )
        let total = normalizedDescendants.count + normalizedSubtrees.count + upserts.count
        if total <= Self.writeBatchSize {
            try Task.checkCancellation()
            let didMutate = try await self.writeChanges(batch)
            if didMutate {
                self.hasUncheckpointedWrites = true
            }
            return !reconcileIncomplete
        }
        try await self.applyChunkedChanges(batch)
        return !reconcileIncomplete
    }

    /// Deletes entries absent from a successful scan and then releases its
    /// seen-path arena. Returns `false` if the seen set was incomplete and
    /// deletion reconciliation had to be skipped.
    @discardableResult
    func finishScan(root: String, generation: String, under path: String? = nil) async throws -> Bool {
        try Task.checkCancellation()
        let root = root.precomposedStringWithCanonicalMapping
        let path = path?.precomposedStringWithCanonicalMapping
        let seen = self.activeScans.removeValue(forKey: generation)
        defer { seen?.release() }
        if seen?.isIncomplete == true {
            try await self.releaseMemory()
            return false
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
        return true
    }

    /// Abandons only the in-memory seen set. Persistent entries already read
    /// during a partial scan remain valid, and no deletion reconciliation runs.
    func discardScan(_ scanID: String) async throws {
        self.activeScans.removeValue(forKey: scanID)?.release()
        try await self.releaseMemory()
    }
}

private extension FileNameIndex {
    func recordSeenPaths(_ paths: [String], in scanID: String) {
        let seen = self.activeScans[scanID] ?? {
            let created = SeenPathSet()
            self.activeScans[scanID] = created
            return created
        }()
        for path in paths {
            seen.insert(path)
        }
    }

    struct FileIndexChangeBatch {
        var upserts: [IndexedFile] = []
        var removeSubtrees: [String] = []
        var removeDescendantsOf: [String] = []
        var reconcileSubtrees: [FileIndexReconcileScope] = []
        var seen: SeenPathSet?
        var invalidateScanStateRoots: [String] = []
    }

    func applyChunkedChanges(_ batch: FileIndexChangeBatch) async throws {
        // Clear affected scan_state rows first so a cancellation mid-chunk
        // never leaves a saved checkpoint vouching for partial mutations.
        if !batch.invalidateScanStateRoots.isEmpty {
            try Task.checkCancellation()
            if try await self.writeChanges(FileIndexChangeBatch(
                invalidateScanStateRoots: batch.invalidateScanStateRoots
            )) {
                self.hasUncheckpointedWrites = true
            }
        }
        for offset in stride(from: 0, to: batch.removeDescendantsOf.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, batch.removeDescendantsOf.count)
            let slice = Array(batch.removeDescendantsOf[offset ..< end])
            if try await self.writeChanges(FileIndexChangeBatch(removeDescendantsOf: slice)) {
                self.hasUncheckpointedWrites = true
            }
        }
        for offset in stride(from: 0, to: batch.removeSubtrees.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, batch.removeSubtrees.count)
            let slice = Array(batch.removeSubtrees[offset ..< end])
            if try await self.writeChanges(FileIndexChangeBatch(removeSubtrees: slice)) {
                self.hasUncheckpointedWrites = true
            }
        }
        if !batch.reconcileSubtrees.isEmpty {
            try Task.checkCancellation()
            if try await self.writeChanges(FileIndexChangeBatch(
                reconcileSubtrees: batch.reconcileSubtrees, seen: batch.seen
            )) {
                self.hasUncheckpointedWrites = true
            }
        }
        for offset in stride(from: 0, to: batch.upserts.count, by: Self.writeBatchSize) {
            try Task.checkCancellation()
            let end = min(offset + Self.writeBatchSize, batch.upserts.count)
            if try await self.writeBatch(Array(batch.upserts[offset ..< end])) {
                self.hasUncheckpointedWrites = true
            }
        }
    }

    func writeBatch(_ files: [IndexedFile]) async throws -> Bool {
        try await self.writeChanges(FileIndexChangeBatch(upserts: files))
    }

    func writeChanges(_ batch: FileIndexChangeBatch) async throws -> Bool {
        try await self.database.write { db in
            let before = db.totalChangesCount
            for root in batch.invalidateScanStateRoots {
                try db.execute(sql: "DELETE FROM scan_state WHERE root = ?", arguments: [root])
            }
            try Self.deleteDescendants(of: batch.removeDescendantsOf, in: db)
            try Self.deleteSubtrees(batch.removeSubtrees, in: db)
            // Reconcile before upserts so a later `.entry` upsert in the same
            // batch cannot be deleted by an earlier subtree's reconciliation.
            try Self.reconcile(batch.reconcileSubtrees, seen: batch.seen, in: db)
            try Self.upsertRows(batch.upserts, in: db)
            return db.totalChangesCount != before
        }
    }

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

    static func reconcile(_ scopes: [FileIndexReconcileScope], seen: SeenPathSet?, in db: Database) throws {
        guard !scopes.isEmpty else { return }
        let query = try db.cachedStatement(sql: """
        SELECT path FROM file_entry WHERE +root = ?
        AND (path = ? OR (path >= ? AND path < ?))
        """)
        let delete = try db.cachedStatement(sql: "DELETE FROM file_entry WHERE path = ?")
        for scope in scopes {
            let cursor = try String.fetchCursor(
                query, arguments: [scope.root, scope.path, scope.path + "/", scope.path + "0"]
            )
            var stalePaths: [String] = []
            while let existing = try cursor.next() {
                if seen?.contains(existing) != true {
                    stalePaths.append(existing)
                }
            }
            for stale in stalePaths {
                try delete.execute(arguments: [stale])
            }
        }
    }

    /// Uses a single `ON CONFLICT(path) DO UPDATE` that assigns only mutable
    /// metadata columns (`generation`, `modifiedAt`, `availability`,
    /// `isDirectory`, `location`, `isNoise`). `name`, `foldedName`, and
    /// `foldedPath` are invariants of `path`, and nested-root ownership changes
    /// are reassigned in `retainRoots`, so SQLite skips dirtying `file_name`
    /// and `file_root` secondary index pages on mtime edits while keeping
    /// single-lookup speed on inserts and unchanged rescans.
    static func upsertRows(_ files: [IndexedFile], in db: Database) throws {
        guard !files.isEmpty else { return }
        let statement = try db.cachedStatement(sql: """
        INSERT INTO file_entry (
            path, name, foldedName, foldedPath, root, generation,
            modifiedAt, availability, isDirectory, location, isNoise
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
            generation = excluded.generation,
            modifiedAt = excluded.modifiedAt,
            availability = excluded.availability,
            isDirectory = excluded.isDirectory,
            location = excluded.location,
            isNoise = excluded.isNoise
        WHERE file_entry.modifiedAt IS NOT excluded.modifiedAt
           OR file_entry.availability IS NOT excluded.availability
           OR file_entry.isDirectory IS NOT excluded.isDirectory
           OR file_entry.location IS NOT excluded.location
           OR file_entry.isNoise IS NOT excluded.isNoise
        """)
        for file in files {
            try statement.execute(arguments: [
                file.path, file.name, file.foldedName, file.foldedPath,
                file.root, file.generation, file.modifiedAt,
                file.availability.rawValue, file.isDirectory, file.location, file.isNoise,
            ])
        }
    }
}
