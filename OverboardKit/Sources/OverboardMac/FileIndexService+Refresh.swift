import Foundation
import OverboardCore

nonisolated extension FileMetadataScanner {
    /// Processes a batch of dirty changes while sharing one path policy,
    /// package classifier, per-root noise tracker, and SQLite write buffer so
    /// burst refreshes land in batched transactions instead of one per file.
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
        for change in changes {
            try Task.checkCancellation()
            try await self.refreshOne(change, context: context, buffer: buffer)
            try await buffer.flushIfFull(to: index)
        }
        try Task.checkCancellation()
        try await buffer.flush(to: index)
        return buffer.failures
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
        }
    }

    /// Shared per-batch state for `refreshBatch`, avoiding repeated
    /// `.gitignore` reads and policy construction across entries in one burst.
    final class RefreshBatchContext {
        let configuredRoots: [URL]
        let canonicalRoots: [URL]
        let exclusions: [String]
        let index: FileNameIndex
        let policy: FileIndexPathPolicy
        let classifier = PackageClassifier()
        private let generation = UUID().uuidString
        private var identities: [String: EntryIdentity] = [:]

        init(configuredRoots: [URL], canonicalRoots: [URL], exclusions: [String], index: FileNameIndex) {
            self.configuredRoots = configuredRoots
            self.canonicalRoots = canonicalRoots
            self.exclusions = exclusions
            self.index = index
            self.policy = FileIndexPathPolicy(roots: canonicalRoots, exclusions: exclusions)
        }

        func identity(for root: URL) -> EntryIdentity {
            if let existing = self.identities[root.path] {
                return existing
            }
            let created = EntryIdentity(root: root, generation: self.generation)
            self.identities[root.path] = created
            return created
        }

        /// Resolves aliases in the parent, but leaves the final component
        /// intact so a symlink event cannot turn into an update of its target.
        func canonicalChangeURL(_ url: URL) -> URL {
            let standardized = url.standardized.path
            if let match = zip(self.configuredRoots, self.canonicalRoots)
                .first(where: { $0.0.standardized.path == standardized })?.1
            {
                return match
            }
            return FileMetadataScanner.canonicalURL(url.deletingLastPathComponent())
                .appendingPathComponent(url.lastPathComponent, isDirectory: url.hasDirectoryPath)
        }
    }

    /// Accumulates entry and shallow-children index mutations across one
    /// refresh batch so SQLite applies them in a single transaction per chunk.
    final class RefreshMutationBuffer {
        var upserts: [IndexedFile] = []
        var removeSubtrees: [String] = []
        var removeDescendantsOf: [String] = []
        var failures: [String] = []
        private var touchedParents = Set<String>()
        private var subtreeRemovalSet = Set<String>()
        private var upsertPaths = Set<String>()
        private var upsertAncestors = Set<String>()

        var pendingCount: Int {
            self.upserts.count + self.removeSubtrees.count + self.removeDescendantsOf.count
        }

        var isEmpty: Bool {
            self.pendingCount == 0
        }

        func recordUpsert(_ file: IndexedFile) {
            self.upserts.append(file)
            self.upsertPaths.insert(file.path)
            var ancestor = Self.parentDirectory(of: file.path)
            self.touchedParents.insert(ancestor)
            while self.upsertAncestors.insert(ancestor).inserted {
                let next = Self.parentDirectory(of: ancestor)
                if next == ancestor || next.isEmpty {
                    break
                }
                ancestor = next
            }
        }

        func recordSubtreeRemoval(_ path: String) {
            let normalized = path.utf8.allSatisfy { $0 < 0x80 } ? path : path.precomposedStringWithCanonicalMapping
            // `applyChanges` runs removals before upserts, so any earlier
            // pending upsert covered by a later removal must be pruned here
            // rather than resurrecting the removed row on flush.
            if self.upsertPaths.contains(normalized) || self.upsertAncestors.contains(normalized) {
                let prefix = normalized + "/"
                self.upserts.removeAll { file in
                    guard file.path == normalized || file.path.hasPrefix(prefix) else { return false }
                    self.upsertPaths.remove(file.path)
                    return true
                }
            }
            self.removeSubtrees.append(normalized)
            self.subtreeRemovalSet.insert(normalized)
            self.touchedParents.insert(Self.parentDirectory(of: normalized))
        }

        func recordDescendantRemoval(_ path: String) {
            let normalized = path.utf8.allSatisfy { $0 < 0x80 } ? path : path.precomposedStringWithCanonicalMapping
            if self.upsertAncestors.contains(normalized) {
                let prefix = normalized + "/"
                self.upserts.removeAll { file in
                    guard file.path.hasPrefix(prefix) else { return false }
                    self.upsertPaths.remove(file.path)
                    return true
                }
            }
            self.removeDescendantsOf.append(normalized)
            self.touchedParents.insert(normalized)
            self.touchedParents.insert(Self.parentDirectory(of: normalized))
        }

        func recordFailure(_ failure: String) {
            if self.failures.count < 12 {
                self.failures.append(failure)
            }
        }

        /// Whether any pending mutation could affect `index.children(under: directory)`.
        func overlaps(directory: String) -> Bool {
            if self.touchedParents.contains(directory) {
                return true
            }
            if self.subtreeRemovalSet.isEmpty {
                return false
            }
            var candidate = directory
            while true {
                if self.subtreeRemovalSet.contains(candidate) {
                    return true
                }
                let parent = Self.parentDirectory(of: candidate)
                if parent == candidate || parent.isEmpty {
                    return false
                }
                candidate = parent
            }
        }

        func flushIfFull(to index: FileNameIndex) async throws {
            guard self.pendingCount >= FileMetadataScanner.scanBatchSize else { return }
            try await self.flush(to: index)
        }

        func flush(to index: FileNameIndex) async throws {
            guard !self.isEmpty else { return }
            let upserts = self.upserts
            let removeSubtrees = self.removeSubtrees
            let removeDescendantsOf = self.removeDescendantsOf
            self.upserts.removeAll(keepingCapacity: true)
            self.removeSubtrees.removeAll(keepingCapacity: true)
            self.removeDescendantsOf.removeAll(keepingCapacity: true)
            self.touchedParents.removeAll(keepingCapacity: true)
            self.subtreeRemovalSet.removeAll(keepingCapacity: true)
            self.upsertPaths.removeAll(keepingCapacity: true)
            self.upsertAncestors.removeAll(keepingCapacity: true)
            try await index.applyChanges(
                upserts: upserts,
                removeSubtrees: removeSubtrees,
                removeDescendantsOf: removeDescendantsOf
            )
        }

        private static func parentDirectory(of path: String) -> String {
            let bytes = path.utf8
            guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")), slash != bytes.startIndex else {
                return "/"
            }
            return String(Substring(bytes[..<slash]))
        }
    }
}
