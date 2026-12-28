import Foundation
import OverboardCore

nonisolated extension FileMetadataScanner {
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

    /// Accumulates entry, shallow-children, and subtree index mutations across
    /// one refresh batch so SQLite applies them in a single transaction per chunk.
    final class RefreshMutationBuffer {
        private(set) var batchScanID = UUID().uuidString
        private(set) var usesBatchScan = false
        var upserts: [IndexedFile] = []
        var removeSubtrees: [String] = []
        var removeDescendantsOf: [String] = []
        var seenPaths: [String] = []
        var reconcileScopes: [FileIndexReconcileScope] = []
        var failures: [String] = []
        private var failedRoots = Set<String>()
        private var flushedIncompleteSubtreeRoots = Set<String>()
        private var touchedParents = Set<String>()
        private var subtreeRemovalSet = Set<String>()
        private var upsertPaths = Set<String>()
        private var upsertAncestors = Set<String>()
        private var walkedScopes: [String] = []

        var pendingCount: Int {
            self.upserts.count + self.removeSubtrees.count + self.removeDescendantsOf.count
        }

        var isEmpty: Bool {
            self.pendingCount == 0 && self.reconcileScopes.isEmpty
                && self.seenPaths.isEmpty && self.failedRoots.isEmpty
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

        func recordSubtreeUpsert(_ file: IndexedFile) {
            self.usesBatchScan = true
            self.seenPaths.append(file.path)
            self.recordUpsert(file)
        }

        func recordWalkedScope(_ path: String) {
            self.walkedScopes.append(Self.precomposed(path))
        }

        func recordReconcileScope(_ scope: FileIndexReconcileScope) {
            self.usesBatchScan = true
            self.reconcileScopes.append(scope)
        }

        func overlapsWalkedScope(_ path: String) -> Bool {
            guard !self.walkedScopes.isEmpty else { return false }
            let normalized = Self.precomposed(path)
            return self.walkedScopes.contains {
                Self.isEqualOrDescendant(normalized, of: $0) || Self.isEqualOrDescendant($0, of: normalized)
            }
        }

        func rotateBatchScan(index: FileNameIndex) async throws {
            try await self.flush(to: index)
            if self.usesBatchScan {
                try? await index.discardScan(self.batchScanID)
                self.usesBatchScan = false
            }
            self.batchScanID = UUID().uuidString
            self.walkedScopes.removeAll(keepingCapacity: true)
        }

        func prunePendingUpserts(under path: String, ownedBy root: String? = nil) {
            let normalized = Self.precomposed(path)
            let normalizedRoot = root.map(Self.precomposed)
            guard self.upsertPaths.contains(normalized) || self.upsertAncestors.contains(normalized) else { return }
            self.upserts.removeAll { file in
                if let normalizedRoot, file.root != normalizedRoot {
                    return false
                }
                guard Self.isEqualOrDescendant(file.path, of: normalized) else { return false }
                self.upsertPaths.remove(file.path)
                return true
            }
        }

        func recordSubtreeRemoval(_ path: String) {
            let normalized = Self.precomposed(path)
            // `applyChanges` runs removals before upserts, so any earlier
            // pending upsert covered by a later removal must be pruned here
            // using UTF-8 byte prefixes (matching SQLite binary ranges).
            self.prunePendingUpserts(under: normalized)
            self.reconcileScopes.removeAll { Self.isEqualOrDescendant($0.path, of: normalized) }
            self.removeSubtrees.append(normalized)
            self.subtreeRemovalSet.insert(normalized)
            self.touchedParents.insert(Self.parentDirectory(of: normalized))
        }

        func recordDescendantRemoval(_ path: String) {
            let normalized = Self.precomposed(path)
            if self.upsertAncestors.contains(normalized) {
                self.upserts.removeAll { file in
                    guard Self.isStrictDescendant(file.path, of: normalized) else { return false }
                    self.upsertPaths.remove(file.path)
                    return true
                }
            }
            self.removeDescendantsOf.append(normalized)
            self.touchedParents.insert(normalized)
            self.touchedParents.insert(Self.parentDirectory(of: normalized))
        }

        func recordFailure(_ failure: String, root: String? = nil) {
            if self.failures.count < 12 {
                self.failures.append(failure)
            }
            if let root {
                self.failedRoots.insert(Self.precomposed(root))
            }
        }

        func markIncompleteSubtreeFlush(root: String) {
            self.flushedIncompleteSubtreeRoots.insert(Self.precomposed(root))
        }

        /// Clears `scan_state` in an uncancelled task if a refresh exits early
        /// (e.g. via cancellation) after flushing partial discovery or logging
        /// per-path failures, so a relaunch never skips missing files.
        func invalidateIncompleteState(in index: FileNameIndex) async {
            let roots = self.failedRoots.union(self.flushedIncompleteSubtreeRoots)
            guard !roots.isEmpty else { return }
            self.failedRoots.removeAll()
            self.flushedIncompleteSubtreeRoots.removeAll()
            await Task {
                for root in roots {
                    try? await index.clearScanState(root: root)
                }
            }.value
        }

        /// Whether any pending mutation could affect `index.children(under: directory)`.
        func overlaps(directory: String) -> Bool {
            let normalized = Self.precomposed(directory)
            if self.touchedParents.contains(normalized) {
                return true
            }
            if !self.reconcileScopes.isEmpty,
               self.reconcileScopes.contains(where: {
                   Self.isEqualOrDescendant(normalized, of: $0.path)
                       || Self.isStrictDescendant($0.path, of: normalized)
               })
            {
                return true
            }
            return self.hasSubtreeRemovalAncestor(of: normalized)
        }

        /// Whether any pending removal covers or sits beneath `subtree`.
        func hasRemovalsOverlapping(subtree: String) -> Bool {
            let normalized = Self.precomposed(subtree)
            if self.hasSubtreeRemovalAncestor(of: normalized) {
                return true
            }
            if self.removeSubtrees.contains(where: { Self.isEqualOrDescendant($0, of: normalized) }) {
                return true
            }
            return self.removeDescendantsOf.contains {
                Self.isEqualOrDescendant(normalized, of: $0) || Self.isEqualOrDescendant($0, of: normalized)
            }
        }

        func flushIfFull(to index: FileNameIndex, inFlightSubtreeRoot: String? = nil) async throws {
            guard self.pendingCount >= FileMetadataScanner.scanBatchSize else { return }
            if let inFlightSubtreeRoot {
                self.flushedIncompleteSubtreeRoots.insert(Self.precomposed(inFlightSubtreeRoot))
            }
            try await self.flush(to: index)
        }

        func flush(to index: FileNameIndex) async throws {
            guard !self.isEmpty else { return }
            let upserts = self.upserts
            let removeSubtrees = self.removeSubtrees
            let removeDescendantsOf = self.removeDescendantsOf
            let seenPaths = self.seenPaths
            let reconcileScopes = self.reconcileScopes
            let invalidateRoots = Array(self.failedRoots)
            self.upserts.removeAll(keepingCapacity: true)
            self.removeSubtrees.removeAll(keepingCapacity: true)
            self.removeDescendantsOf.removeAll(keepingCapacity: true)
            self.seenPaths.removeAll(keepingCapacity: true)
            self.reconcileScopes.removeAll(keepingCapacity: true)
            self.failedRoots.removeAll(keepingCapacity: true)
            self.touchedParents.removeAll(keepingCapacity: true)
            self.subtreeRemovalSet.removeAll(keepingCapacity: true)
            self.upsertPaths.removeAll(keepingCapacity: true)
            self.upsertAncestors.removeAll(keepingCapacity: true)
            do {
                let reconciled = try await index.applyChanges(
                    upserts: upserts,
                    removeSubtrees: removeSubtrees,
                    removeDescendantsOf: removeDescendantsOf,
                    seenIn: self.usesBatchScan ? self.batchScanID : nil,
                    seenPaths: seenPaths,
                    reconcileSubtrees: reconcileScopes,
                    invalidateScanStateRoots: invalidateRoots
                )
                if !reconciled {
                    for scope in reconcileScopes {
                        self.recordFailure("Scan reconciliation incomplete", root: scope.root)
                    }
                    await self.invalidateIncompleteState(in: index)
                }
            } catch {
                self.failedRoots.formUnion(invalidateRoots)
                throw error
            }
        }

        private func hasSubtreeRemovalAncestor(of path: String) -> Bool {
            guard !self.subtreeRemovalSet.isEmpty else { return false }
            var candidate = path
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

        private static func precomposed(_ path: String) -> String {
            path.utf8.allSatisfy { $0 < 0x80 } ? path : path.precomposedStringWithCanonicalMapping
        }

        private static func isEqualOrDescendant(_ path: String, of ancestor: String) -> Bool {
            let bytes = path.utf8
            let prefix = ancestor.utf8
            guard bytes.starts(with: prefix) else { return false }
            return bytes.count == prefix.count
                || bytes[bytes.index(bytes.startIndex, offsetBy: prefix.count)] == UInt8(ascii: "/")
        }

        private static func isStrictDescendant(_ path: String, of ancestor: String) -> Bool {
            let bytes = path.utf8
            let prefix = ancestor.utf8
            guard bytes.count > prefix.count, bytes.starts(with: prefix) else { return false }
            return bytes[bytes.index(bytes.startIndex, offsetBy: prefix.count)] == UInt8(ascii: "/")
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
