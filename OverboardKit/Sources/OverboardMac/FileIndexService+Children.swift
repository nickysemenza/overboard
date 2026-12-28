import Foundation
import OverboardCore

nonisolated extension FileMetadataScanner {
    /// Reconciles one level, preserving known child-directory subtrees. A
    /// newly discovered directory still needs a recursive discovery pass.
    /// Upserts, descendant cleanups, and child removals accumulate into
    /// `buffer` so deleting many files from one or more folders lands in a
    /// single SQLite transaction instead of one transaction per file.
    static func refreshChildren(
        _ directory: URL,
        root: URL,
        context: RefreshBatchContext,
        buffer: RefreshMutationBuffer
    ) async throws {
        let previous = try await context.index.children(under: directory.path, root: root.path)
        let state = ChildrenScanState()
        let childContext = ChildrenScanContext(
            root: root,
            batch: context,
            known: Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })
        )
        var budget = FileIndexScanBudget()

        if directory.path != root.path,
           let metadata = try? BulkDirectoryWalker.stat(path: directory.path)
        {
            buffer.recordUpsert(self.entry(path: directory.path, metadata: metadata, identity: childContext.identity))
        }
        let listing = BulkDirectoryWalker().list(path: directory.path)
        if let error = listing.error {
            state.hadFailure = true
            buffer.recordFailure("\(directory.path): \(error.message)")
        }
        for metadata in listing.entries {
            try Task.checkCancellation()
            try await budget.yieldIfNeeded()
            try await self.refreshChild(metadata, in: directory.path, context: childContext, state: state,
                                        buffer: buffer)
            try await buffer.flushIfFull(to: context.index)
        }
        try Task.checkCancellation()
        // Enumeration/access failures cannot be interpreted as deletions.
        if !state.hadFailure {
            for child in previous where !state.seen.contains(child.path) {
                buffer.recordSubtreeRemoval(child.path)
            }
        }
    }

    private static func refreshChild(
        _ metadata: BulkEntry,
        in directory: String,
        context: ChildrenScanContext,
        state: ChildrenScanState,
        buffer: RefreshMutationBuffer
    ) async throws {
        guard self.isIndexable(metadata) else { return }
        // NFD names from the kernel must match the precomposed (NFC) paths
        // stored in the index and compared byte-wise by `FileIndexPathPolicy`.
        let name = metadata.name.utf8.allSatisfy { $0 < 0x80 }
            ? metadata.name
            : metadata.name.precomposedStringWithCanonicalMapping
        let path = self.join(directory, name)
        guard context.batch.policy.owner(ofPath: path)?.path == context.root.path else { return }
        let canonicalPath = path.utf8.allSatisfy { $0 < 0x80 } ? path : path.precomposedStringWithCanonicalMapping
        state.seen.insert(canonicalPath)
        if metadata.isDirectory, !self.isPackage(metadata, classifier: context.batch.classifier) {
            if context.known[canonicalPath]?.isDirectory != true {
                try await buffer.flush(to: context.batch.index)
                let failures = try await self.scan(
                    root: context.root,
                    exclusions: context.batch.exclusions,
                    generation: context.identity.generation,
                    index: context.batch.index,
                    under: URL(fileURLWithPath: path, isDirectory: true),
                    roots: context.batch.canonicalRoots
                )
                for failure in failures {
                    state.hadFailure = true
                    buffer.recordFailure(failure)
                }
            }
        } else if context.known[canonicalPath]?.isDirectory == true {
            buffer.recordDescendantRemoval(canonicalPath)
        }
        buffer.recordUpsert(self.entry(path: path, metadata: metadata, identity: context.identity))
    }
}

private final nonisolated class ChildrenScanState {
    var seen = Set<String>()
    var hadFailure = false
}

private nonisolated struct ChildrenScanContext {
    let root: URL
    let batch: FileMetadataScanner.RefreshBatchContext
    let known: [String: IndexedFile]
    let identity: FileMetadataScanner.EntryIdentity

    init(root: URL, batch: FileMetadataScanner.RefreshBatchContext, known: [String: IndexedFile]) {
        self.root = root
        self.batch = batch
        self.known = known
        self.identity = batch.identity(for: root)
    }
}
