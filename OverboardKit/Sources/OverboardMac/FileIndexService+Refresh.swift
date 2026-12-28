import Foundation
import OverboardCore

nonisolated extension FileMetadataScanner {
    /// Processes a batch of dirty changes while sharing one path policy,
    /// package classifier, per-root noise tracker, and SQLite write buffer so
    /// burst refreshes — including sibling `.subtree` creations — land in
    /// batched transactions instead of one per file or directory.
    static func refreshBatch(
        _ changes: [FileIndexChange],
        roots: [URL],
        exclusions: [String],
        index: FileNameIndex
    ) async throws -> [String] {
        guard !changes.isEmpty else { return [] }
        try Task.checkCancellation()
        let canonicalRoots = roots.map(self.canonicalURL)
        let context = RefreshBatchContext(
            configuredRoots: roots,
            canonicalRoots: canonicalRoots,
            exclusions: exclusions,
            index: index
        )
        let buffer = RefreshMutationBuffer()
        do {
            for change in changes {
                try Task.checkCancellation()
                try await self.refreshOne(change, context: context, buffer: buffer)
                try await buffer.flushIfFull(to: index)
            }
            try Task.checkCancellation()
            try await buffer.flush(to: index)
            if buffer.usesBatchScan {
                try? await index.discardScan(buffer.batchScanID)
            }
            return buffer.failures
        } catch {
            if buffer.usesBatchScan {
                try? await index.discardScan(buffer.batchScanID)
            }
            throw error
        }
    }

    private static func refreshOne(
        _ change: FileIndexChange,
        context: RefreshBatchContext,
        buffer: RefreshMutationBuffer
    ) async throws {
        let url = context.canonicalChangeURL(change.path)
        guard let root = context.policy.owner(of: url),
              !self.hasPackageAncestor(url.path, root: root.path, classifier: context.classifier)
        else {
            buffer.recordSubtreeRemoval(url.path)
            return
        }
        let metadata: BulkEntry?
        do {
            metadata = try self.statOrNil(url.path)
        } catch let error as BulkDirectoryError {
            // Preserve existing metadata and keep processing the rest of the
            // batch when one path is unreadable (e.g. EACCES).
            buffer.recordFailure("\(url.path): \(error.message)")
            return
        }
        guard let metadata, !metadata.isSymbolicLink else {
            buffer.recordSubtreeRemoval(url.path)
            return
        }
        let isPackage = self.isPackage(metadata, classifier: context.classifier)
        if metadata.isDirectory, !isPackage {
            try await self.refreshDirectoryChange(
                FileIndexChange(path: url, scope: change.scope),
                root: root, metadata: metadata, context: context, buffer: buffer
            )
            return
        }
        buffer.recordDescendantRemoval(url.path)
        let identity = context.identity(for: root)
        buffer.recordUpsert(self.entry(path: url.path, metadata: metadata, identity: identity))
    }

    private static func refreshDirectoryChange(
        _ change: FileIndexChange,
        root: URL,
        metadata: BulkEntry,
        context: RefreshBatchContext,
        buffer: RefreshMutationBuffer
    ) async throws {
        let url = change.path
        switch change.scope {
        case .entry:
            guard url.path != root.path else { return }
            let identity = context.identity(for: root)
            buffer.recordUpsert(self.entry(path: url.path, metadata: metadata, identity: identity))
        case .children:
            if buffer.overlaps(directory: url.path) {
                try await buffer.flush(to: context.index)
            }
            try await self.refreshChildren(url, root: root, context: context, buffer: buffer)
        case .subtree:
            if url.path == root.path {
                if !buffer.isEmpty {
                    try await buffer.flush(to: context.index)
                }
                let failures = try await self.scan(
                    root: root, exclusions: context.exclusions, generation: UUID().uuidString,
                    index: context.index, under: url, roots: context.canonicalRoots
                )
                for failure in failures {
                    buffer.recordFailure(failure)
                }
                return
            }
            _ = try await self.walkSubtreeIntoBuffer(
                directory: url, root: root, metadata: metadata, context: context, buffer: buffer
            )
        }
    }

    /// Walks a non-root directory subtree into `buffer` so sibling `.subtree`
    /// events and newly discovered child folders share one `NoiseTracker` and
    /// one SQLite transaction instead of opening a transaction per directory.
    /// Returns `true` when any directory listing under `directory` failed.
    @discardableResult
    static func walkSubtreeIntoBuffer(
        directory: URL,
        root: URL,
        metadata: BulkEntry,
        context: RefreshBatchContext,
        buffer: RefreshMutationBuffer
    ) async throws -> Bool {
        if buffer.overlapsWalkedScope(directory.path) {
            try await buffer.rotateBatchScan(index: context.index)
        } else if buffer.hasRemovalsOverlapping(subtree: directory.path) {
            try await buffer.flush(to: context.index)
        }
        buffer.prunePendingUpserts(under: directory.path)
        buffer.recordWalkedScope(directory.path)
        let identity = context.identity(for: root)
        buffer.recordSubtreeUpsert(self.entry(path: directory.path, metadata: metadata, identity: identity))

        var budget = FileIndexScanBudget()
        let walker = BulkDirectoryWalker()
        var pending = [directory.path]
        var hadFailure = false
        while let current = pending.popLast() {
            try Task.checkCancellation()
            let listing = walker.list(path: current)
            if let error = listing.error {
                hadFailure = true
                buffer.recordFailure("\(current): \(error.message)")
            }
            for entry in listing.entries {
                try Task.checkCancellation()
                try await budget.yieldIfNeeded()
                guard self.isIndexable(entry) else { continue }
                let name = entry.name.utf8.allSatisfy { $0 < 0x80 }
                    ? entry.name
                    : entry.name.precomposedStringWithCanonicalMapping
                let path = self.join(current, name)
                guard context.policy.ownsChild(
                    name: name, path: path, inDirectory: current, ownedBy: root.path
                ) else { continue }
                if entry.isDirectory, !self.isPackage(entry, classifier: context.classifier) {
                    pending.append(path)
                }
                buffer.recordSubtreeUpsert(self.entry(path: path, metadata: entry, identity: identity))
                try await buffer.flushIfFull(to: context.index)
            }
        }
        if !hadFailure {
            buffer.recordReconcileScope(FileIndexReconcileScope(root: root.path, path: directory.path))
        }
        return hadFailure
    }
}
