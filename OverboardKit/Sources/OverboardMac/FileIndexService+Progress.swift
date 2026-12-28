import CoreServices
import Darwin
import Foundation
import OverboardCore

/// Persisted scan progress: lets a relaunch replay FSEvents history for roots
/// whose index is already complete instead of re-enumerating them.
///
/// The invariant everything here protects is "a saved event ID never runs ahead
/// of the index". Missing an ID costs a longer replay; passing one costs a
/// silently stale index, which nothing would ever repair. So every path that
/// moves an ID forward demands that nothing is dirty, no scan or refresh is in
/// flight, no history replay is pending, and no earlier pass aborted or hit
/// per-path read/permission failures. Idle WAL truncation still runs when
/// progress is blocked so an unreadable folder never leaves a large WAL behind.
extension FileIndexService {
    /// Bump when the scanner's notion of what to index changes (noise rules,
    /// what counts as hidden, ...): saved progress then stops matching and every
    /// root is scanned in full once. Not tied to the app build, because a
    /// dogfood relaunch is exactly the case this exists to make cheap.
    ///
    /// - 2: data bundles such as Lightroom's `.lrdata` became opaque packages.
    nonisolated static let scanStateVersion = 2

    /// FSEvents history is pruned by fseventsd without any signal to a stream
    /// that asks for an ID older than what remains, so progress older than this
    /// is not trusted.
    nonisolated static let maxResumeAge: TimeInterval = 7 * 24 * 60 * 60

    /// Minimum spacing between progress checkpoints, which flush the streams
    /// and write the database.
    nonisolated static let checkpointInterval: TimeInterval = 60

    /// Stable across launches (unlike `Hasher`): FNV-1a over everything that
    /// changes which files get indexed.
    nonisolated static func configHash(roots: [URL], exclusions: [String]) -> String {
        let normalizedExclusions = exclusions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let lines = ["v\(self.scanStateVersion)"] + roots.map(\.path).sorted() + ["--"] + normalizedExclusions.sorted()
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in lines.joined(separator: "\n").utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }

    /// The volume's FSEvents UUID. Event IDs mean nothing on another volume (or
    /// after the volume's event log was reset), so progress carries this.
    nonisolated static func deviceUUID(of root: URL) -> String? {
        var info = stat()
        guard stat(root.path, &info) == 0,
              let uuid = FSEventsCopyUUIDForDevice(info.st_dev),
              let string = CFUUIDCreateString(nil, uuid)
        else { return nil }
        return string as String
    }

    /// The event ID to replay from for each root whose saved progress is still
    /// trustworthy, keyed by root path. Roots absent from the result need a
    /// full scan.
    nonisolated static func resumePoints(
        roots: [URL], states: [FileIndexScanState], configHash: String, now: Date = Date(),
        currentEventID: UInt64 = FSEventsGetCurrentEventId(),
        deviceUUID: (URL) -> String? = FileIndexService.deviceUUID(of:)
    ) -> [String: UInt64] {
        var points: [String: UInt64] = [:]
        for root in roots {
            guard let state = states.first(where: { $0.root == root.path.precomposedStringWithCanonicalMapping }),
                  state.configHash == configHash,
                  state.eventID <= currentEventID,
                  now.timeIntervalSince(state.completedAt) < self.maxResumeAge,
                  deviceUUID(root) == state.deviceUUID
            else { continue }
            points[root.path] = state.eventID
        }
        return points
    }

    func resetProgress() {
        self.isProgressBlocked = false
        self.verifiedEventID = 0
        self.persistedEventID = 0
        self.lastCheckpoint = nil
        self.pendingHistoryStreams = 0
    }

    /// Drops saved `scan_state` for roots affected by a failed or aborted
    /// refresh so the next launch runs a full scan instead of replaying a
    /// shallow `.children` diff that could skip unreadable subdirectories.
    func invalidateProgress(for changes: [FileIndexChange], fallbackToAll: Bool, index: FileNameIndex) async {
        let roots: [URL]
        if fallbackToAll {
            roots = self.activeRoots
        } else {
            var seen = Set<String>()
            var matched: [URL] = []
            for change in changes {
                let parentResolved = FileMetadataScanner.canonicalURL(change.path.deletingLastPathComponent())
                    .appendingPathComponent(change.path.lastPathComponent, isDirectory: change.path.hasDirectoryPath)
                let fullResolved = FileMetadataScanner.canonicalURL(change.path)
                for candidate in [parentResolved, fullResolved] {
                    if let owner = self.pathPolicy.owner(of: candidate), seen.insert(owner.path).inserted {
                        matched.append(owner)
                    }
                }
            }
            roots = matched.isEmpty ? self.activeRoots : matched
        }
        await Task {
            for root in roots {
                try? await index.clearScanState(root: root.path)
            }
        }.value
    }

    /// Whether the index is idle for WAL truncation (even if progress is blocked).
    private var isIdleForWALMaintenance: Bool {
        !self.isIndexing && self.refreshTask == nil && self.dirtyPaths.isEmpty && self.index != nil
    }

    /// Whether the index provably reflects every event delivered so far.
    private var isIdleForCheckpoint: Bool {
        self.isIdleForWALMaintenance && !self.isProgressBlocked
            && self.pendingHistoryStreams == 0 && !self.eventStreams.isEmpty
    }

    /// Advances the saved event ID to "now", once the index has caught up, and
    /// truncates the WAL once bursts settle to idle.
    ///
    /// "Now" is only safe because of the flush: the roots may be split across
    /// streams that deliver independently, so having handled event 100 from one
    /// stream says nothing about event 95 on another. Flushing makes every
    /// stream hand over what it holds; hopping through the (serial) event queue
    /// before returning to main guarantees those callbacks' own main-actor hops
    /// have already been queued ahead of the completion check, which then
    /// re-verifies that nothing became dirty in the meantime.
    func checkpointProgressIfIdle() {
        guard self.isIdleForWALMaintenance else { return }
        if let last = self.lastCheckpoint {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < Self.checkpointInterval {
                self.scheduleDeferredIdleCheckpoint(delay: .seconds(Self.checkpointInterval - elapsed))
                return
            }
        }
        self.idleCheckpointTask?.cancel()
        self.idleCheckpointTask = nil
        self.lastCheckpoint = Date()
        guard self.isIdleForCheckpoint else {
            if let index {
                Task { try? await index.checkpointIfNeededWhenIdle() }
            }
            return
        }
        let candidate = UInt64(FSEventsGetCurrentEventId())
        let generation = self.lifecycleGeneration
        for stream in self.eventStreams {
            FSEventStreamFlushSync(stream)
        }
        self.eventQueue.async {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.completeCheckpoint(candidate, generation: generation) }
            }
        }
    }

    /// Schedules one deferred idle checkpoint when a burst finishes inside the
    /// 60-second throttle window, so the WAL still truncates once the window
    /// expires without polling.
    private func scheduleDeferredIdleCheckpoint(delay: Duration) {
        guard self.idleCheckpointTask == nil else { return }
        let generation = self.lifecycleGeneration
        self.idleCheckpointTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.lifecycleGeneration == generation, !self.isStopped else { return }
            self.idleCheckpointTask = nil
            self.checkpointProgressIfIdle()
        }
    }

    private func completeCheckpoint(_ eventID: UInt64, generation: Int) {
        guard generation == self.lifecycleGeneration, !self.isStopped, self.isIdleForCheckpoint else { return }
        self.verifiedEventID = max(self.verifiedEventID, eventID)
        let shouldAdvance = self.verifiedEventID > self.persistedEventID
        let persistedID = self.verifiedEventID
        if shouldAdvance {
            self.persistedEventID = persistedID
        }
        guard let index else { return }
        let configHash = self.activeConfigHash
        Task {
            if shouldAdvance {
                try? await index.advanceScanStates(to: persistedID, configHash: configHash)
            }
            try? await index.checkpointIfNeededWhenIdle()
        }
    }

    /// Called as the service stops: persists the last verified ID if the index
    /// is still caught up. Never recomputes one; a stop cannot flush streams.
    func persistProgressOnStop() {
        guard !self.isIndexing, self.refreshTask == nil, self.dirtyPaths.isEmpty, !self.isProgressBlocked,
              self.pendingHistoryStreams == 0
        else { return }
        self.persistVerifiedProgress()
    }

    private func persistVerifiedProgress() {
        guard let index, self.verifiedEventID > self.persistedEventID else { return }
        let eventID = self.verifiedEventID
        let configHash = self.activeConfigHash
        self.persistedEventID = eventID
        Task { try? await index.advanceScanStates(to: eventID, configHash: configHash) }
    }

    /// Scans a single root and folds its failures/count into the published state.
    /// A clean scan records the event ID taken *before* it began: changes made
    /// while it ran are then replayed rather than assumed seen.
    func scanRoot(_ root: URL, exclusions: [String], configHash: String, index: FileNameIndex) async throws {
        guard !Task.isCancelled else { return }
        self.status = "Indexing \(Self.locationName(root))…"
        let generation = UUID().uuidString
        let startEventID = UInt64(FSEventsGetCurrentEventId())
        try await index.clearScanState(root: root.path)
        let request = FileIndexScanRequest(
            root: root, exclusions: exclusions, generation: generation, index: index, roots: self.activeRoots
        )
        let scan = self.operations.scan
        // Discovery is a one-off bulk walk nobody is waiting on; incremental
        // refreshes stay at `.utility` because a user just changed something.
        let worker = Task.detached(priority: .background) {
            try await scan(request)
        }
        let failures = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        let fileCount = try await index.count()
        try Task.checkCancellation()
        if failures.isEmpty, let deviceUUID = Self.deviceUUID(of: root) {
            try await index.saveScanState(FileIndexScanState(
                root: root.path, deviceUUID: deviceUUID, eventID: startEventID, configHash: configHash
            ))
        }
        self.issues += failures
        self.fileCount = fileCount
        self.onChange()
    }

    /// The full-index pass driven by `rebuild()`: opens/prepares the index,
    /// starts watching, then scans each root in turn.
    func runScan(roots: [URL], exclusions: [String], clear: Bool) async throws {
        self.isIndexing = true
        if self.index == nil {
            let directory = try OverboardDatabase.defaultDirectory()
            self.index = try FileNameIndex(url: directory.appendingPathComponent("filenames.sqlite"))
        }
        guard let index = self.index else { return }
        // Runs before any scan or mutation touches `file_entry` so an older
        // index whose `file_fts` still holds noise postings is rebuilt cleanly
        // before the new `isNoise = 0` delete/update triggers run.
        _ = try await index.compactIfNeeded()
        try Task.checkCancellation()
        if clear {
            try await index.reset()
        }
        try await index.retainRoots(roots.map(\.path))
        guard !Task.isCancelled else { return }
        // A root whose saved progress is still valid skips its scan; the stream
        // replays what changed since the oldest of those IDs instead. `clear`
        // already dropped every saved state with the entries.
        let configHash = Self.configHash(roots: roots, exclusions: exclusions)
        self.activeConfigHash = configHash
        let resumed = try await Self.resumePoints(
            roots: roots, states: index.scanStates(), configHash: configHash
        )
        try Task.checkCancellation()
        self.watch(roots, since: resumed.values.min())
        // Home is watched through its visible child folders plus a vnode
        // watcher that only sees changes after launch, so a resumed home root
        // needs a shallow children reconcile to catch top-level files and
        // folders added, removed, or renamed while Overboard wasn't running.
        if resumed[self.watchedHome] != nil {
            self.enqueueChange(self.watchedHome, scope: .children)
        }
        let initialCount = try await index.count()
        try Task.checkCancellation()
        self.fileCount = initialCount
        var scannedAny = false
        for root in roots where resumed[root.path] == nil {
            scannedAny = true
            try await self.scanRoot(root, exclusions: exclusions, configHash: configHash, index: index)
            guard !Task.isCancelled else { return }
        }
        // Reclaim freelist bloat if a version-bumped rescan just deleted a
        // large number of entries (such as newly recognized opaque packages).
        let compacted = try await index.compactIfNeeded()
        if scannedAny, !compacted {
            try await index.checkpointAndReleaseMemory()
        }
        try Task.checkCancellation()
        self.isIndexing = false
        self.status = Self.statusMessage(fileCount: self.fileCount, hasIssues: !self.issues.isEmpty)
        self.startLastOpenedSync(index: index)
        self.onChange()
        self.signalReconcile()
        if !self.dirtyPaths.isEmpty {
            self.scheduleFollowUpRefresh(delay: .seconds(3))
        }
    }
}
