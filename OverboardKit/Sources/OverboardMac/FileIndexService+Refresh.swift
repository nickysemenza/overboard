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
            await buffer.invalidateIncompleteState(in: index)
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
            // batch when one path is unreadable (e.g. EACCES). Resolve the
            // canonical prefix too so case-different spellings still invalidate
            // the actual nested root's saved progress.
            buffer.recordFailure("\(url.path): \(error.message)", root: root.path)
            if let canonicalOwner = context.policy.owner(of: Self.canonicalURL(url)),
               canonicalOwner.path != root.path
            {
                buffer.recordFailure("\(url.path): \(error.message)", root: canonicalOwner.path)
            }
            return
        }
        guard let metadata, !metadata.isSymbolicLink else {
            buffer.recordSubtreeRemoval(url.path)
            return
        }
        guard let target = try self.resolveCanonicalTarget(
            url: url, root: root, metadata: metadata, context: context, buffer: buffer
        ) else { return }
        let isPackage = self.isPackage(target.metadata, classifier: context.classifier)
        if target.metadata.isDirectory, !isPackage {
            try await self.refreshDirectoryChange(
                FileIndexChange(path: target.url, scope: change.scope),
                root: target.root, metadata: target.metadata, context: context, buffer: buffer
            )
            return
        }
        buffer.recordDescendantRemoval(target.url.path)
        let identity = context.identity(for: target.root)
        buffer.recordUpsert(self.entry(path: target.url.path, metadata: target.metadata, identity: identity))
    }

    private struct ResolvedRefreshTarget {
        let url: URL
        let root: URL
        let metadata: BulkEntry
    }

    /// Resolves the actual on-disk spelling after the symlink check so a
    /// case-only rename on case-insensitive APFS drops the obsolete spelling
    /// instead of indexing duplicate subtrees under both spellings.
    private static func resolveCanonicalTarget(
        url: URL,
        root: URL,
        metadata: BulkEntry,
        context: RefreshBatchContext,
        buffer: RefreshMutationBuffer
    ) throws -> ResolvedRefreshTarget? {
        let targetURL = Self.canonicalURL(url)
        guard targetURL.path != url.path else {
            return ResolvedRefreshTarget(url: url, root: root, metadata: metadata)
        }
        buffer.recordSubtreeRemoval(url.path)
        guard let resolvedRoot = context.policy.owner(of: targetURL),
              !self.hasPackageAncestor(targetURL.path, root: resolvedRoot.path, classifier: context.classifier)
        else {
            buffer.recordSubtreeRemoval(targetURL.path)
            return nil
        }
        do {
            guard let resolvedMetadata = try self.statOrNil(targetURL.path),
                  !resolvedMetadata.isSymbolicLink
            else {
                buffer.recordSubtreeRemoval(targetURL.path)
                return nil
            }
            return ResolvedRefreshTarget(url: targetURL, root: resolvedRoot, metadata: resolvedMetadata)
        } catch let error as BulkDirectoryError {
            buffer.recordFailure("\(targetURL.path): \(error.message)", root: resolvedRoot.path)
            return nil
        }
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
                buffer.markIncompleteSubtreeFlush(root: root.path)
                let failures = try await self.scan(
                    root: root, exclusions: context.exclusions, generation: UUID().uuidString,
                    index: context.index, under: url, roots: context.canonicalRoots
                )
                for failure in failures {
                    buffer.recordFailure(failure, root: root.path)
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
        let walker = BulkDirectoryWalker()
        let rootListing = walker.list(path: directory.path)
        if let error = rootListing.error {
            // Do not insert an unreadable newly discovered directory into
            // `file_entry`, so a later `.children` replay still recurses into it.
            buffer.recordFailure("\(directory.path): \(error.message)", root: root.path)
            return true
        }
        if buffer.overlapsWalkedScope(directory.path) {
            try await buffer.rotateBatchScan(index: context.index)
        } else if buffer.hasRemovalsOverlapping(subtree: directory.path) {
            try await buffer.flush(to: context.index)
        }
        buffer.prunePendingUpserts(under: directory.path, ownedBy: root.path)
        buffer.recordWalkedScope(directory.path)
        let identity = context.identity(for: root)
        buffer.recordSubtreeUpsert(self.entry(path: directory.path, metadata: metadata, identity: identity))

        var walk = SubtreeWalk(root: root, identity: identity, context: context, buffer: buffer)
        var hadFailure = false
        try await walk.collect(rootListing.entries, in: directory.path)
        while let current = walk.pending.popLast() {
            try Task.checkCancellation()
            let listing = walker.list(path: current)
            if let error = listing.error {
                hadFailure = true
                buffer.recordFailure("\(current): \(error.message)", root: root.path)
            }
            try await walk.collect(listing.entries, in: current)
        }
        if !hadFailure {
            buffer.recordReconcileScope(FileIndexReconcileScope(root: root.path, path: directory.path))
        }
        return hadFailure
    }

    private struct SubtreeWalk {
        let root: URL
        let identity: EntryIdentity
        let context: RefreshBatchContext
        let buffer: RefreshMutationBuffer
        var pending: [String] = []
        var budget = FileIndexScanBudget()

        mutating func collect(_ entries: [BulkEntry], in directory: String) async throws {
            for entry in entries {
                try Task.checkCancellation()
                try await self.budget.yieldIfNeeded()
                guard FileMetadataScanner.isIndexable(entry) else { continue }
                let name = entry.name.utf8.allSatisfy { $0 < 0x80 }
                    ? entry.name
                    : entry.name.precomposedStringWithCanonicalMapping
                let path = FileMetadataScanner.join(directory, name)
                guard self.context.policy.ownsChild(
                    name: name, path: path, inDirectory: directory, ownedBy: self.root.path
                ) else { continue }
                if entry.isDirectory, !FileMetadataScanner.isPackage(entry, classifier: self.context.classifier) {
                    self.pending.append(path)
                }
                self.buffer.recordSubtreeUpsert(
                    FileMetadataScanner.entry(path: path, metadata: entry, identity: self.identity)
                )
                try await self.buffer.flushIfFull(to: self.context.index, inFlightSubtreeRoot: self.root.path)
            }
        }
    }
}
