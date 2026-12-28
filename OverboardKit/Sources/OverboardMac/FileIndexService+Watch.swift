import CoreServices
import Foundation
import OverboardCore

/// FSEvents watching and the debounced incremental refresh it drives.
extension FileIndexService {
    func scheduleRefresh(delay: Duration = .seconds(3)) {
        guard !self.isIndexing, !self.isStopped, self.refreshTask == nil else { return }
        self.idleCheckpointTask?.cancel()
        self.idleCheckpointTask = nil
        self.scheduledRefreshDelay = delay
        let lifecycle = self.lifecycleGeneration
        self.refreshTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, !self.isStopped, self.lifecycleGeneration == lifecycle,
                  let index = self.index else { return }
            await self.performRefresh(index: index)
        }
    }

    /// Scans every dirty directory against the active roots, then folds the
    /// result into the published state. Runs on the debounce timer fired by
    /// `scheduleRefresh()`.
    private func performRefresh(index: FileNameIndex) async {
        let directories = self.consumeDirtyChanges()
        self.pendingLossSince = nil
        let lifecycle = self.lifecycleGeneration
        self.isIndexing = true
        var progressClean = false
        defer {
            if self.lifecycleGeneration == lifecycle, !self.isStopped {
                self.isIndexing = false
                self.refreshTask = nil
                self.signalReconcile()
                if !Task.isCancelled, !self.dirtyPaths.isEmpty {
                    self.scheduleFollowUpRefresh(delay: .seconds(1))
                }
                if !progressClean {
                    // `consumeDirtyChanges` already removed these paths, so an
                    // aborted pass or per-path failure has unindexed work.
                    // Never advance `scan_state` past it; replay on next launch
                    // re-finds it once permissions or transient errors clear.
                    self.isProgressBlocked = true
                }
                self.checkpointProgressIfIdle()
            }
        }
        let outcome = await self.refreshDirectories(directories, index: index)
        guard outcome != .aborted, !Task.isCancelled else { return }
        let fileCount = await (try? index.count()) ?? self.fileCount
        guard !Task.isCancelled, self.lifecycleGeneration == lifecycle, !self.isStopped else { return }
        self.fileCount = fileCount
        self.status = Self.statusMessage(fileCount: self.fileCount, hasIssues: !self.issues.isEmpty)
        self.onChange()
        progressClean = outcome == .succeeded
    }

    private enum RefreshOutcome {
        case succeeded, completedWithFailures, aborted
    }

    /// Refreshes one consumed batch of dirty changes in a single utility task
    /// so entry, shallow-children, and sibling-subtree mutations land in
    /// batched SQLite transactions rather than one transaction per file/folder.
    private func refreshDirectories(_ changes: [FileIndexChange], index: FileNameIndex) async -> RefreshOutcome {
        let roots = self.activeRoots
        let exclusions = self.activeExclusions
        let refreshBatch = self.operations.refreshBatch
        let worker = Task.detached(priority: .utility) {
            try await refreshBatch(FileIndexBatchRefreshRequest(
                changes: changes, roots: roots, exclusions: exclusions, index: index
            ))
        }
        do {
            let failures = try await withTaskCancellationHandler { try await worker.value } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return .aborted }
            self.issues = Array((self.issues + failures).suffix(12))
            return failures.isEmpty ? .succeeded : .completedWithFailures
        } catch {
            return .aborted
        }
    }

    /// Schedules the work a finished pass left behind. A drop that arrived
    /// while the pass ran still owes its quiet period: following up after the
    /// usual short delay would restart a full rescan straight into the burst
    /// that caused the drop.
    func scheduleFollowUpRefresh(delay: Duration) {
        if self.pendingLossSince != nil {
            self.scheduleLossRecovery()
        } else {
            self.scheduleRefresh(delay: delay)
        }
    }

    /// One FSEvents stream's configuration.
    nonisolated struct StreamPlan: Equatable, Sendable {
        var paths: [String]
        var exclusions: [String]
        /// The roots whose events this stream carries; a drop on it rescans
        /// only these.
        var roots: [String]
        /// Whether `paths` are home's visible folders standing in for home,
        /// re-derived whenever that set changes.
        var watchesHomeChildren = false
    }

    /// Splits roots into streams so `~/Library` and home's dot-directories
    /// never reach FSEvents at all.
    ///
    /// Home is watched through `homeChildren`, its visible top-level folders,
    /// instead of directly: excluding `~/Library` and the dot-directories
    /// (caches, agent worktrees, package stores) would take far more than the
    /// eight exclusion slots FSEvents allows, and what slipped through
    /// overflowed the stream into `UserDropped` full rescans. Home's own
    /// entries are left to a vnode watch (`startHomeSource`). Roots inside
    /// one of those folders ride along on its stream.
    ///
    /// The cloud roots live inside `~/Library`, so they get a stream of their
    /// own; any other root shares one that still excludes `~/Library` should
    /// it contain it. Exclusions must sit strictly inside a stream's paths,
    /// must not swallow one, and are capped at eight. The lexical prefilter
    /// still runs, so a refused exclusion costs only efficiency.
    nonisolated static func streamPlans(
        roots: [String], home: String, homeChildren: [String] = [], excluded: [String]
    ) -> [StreamPlan] {
        func isWithin(_ path: String, _ directory: String) -> Bool {
            path == directory || path.hasPrefix(directory + "/")
        }
        func exclusions(for paths: [String], candidates: [String]) -> [String] {
            var kept: [String] = []
            for candidate in candidates where !kept.contains(candidate) {
                let isInside = paths.contains { candidate.hasPrefix($0 + "/") }
                let swallowsPath = paths.contains { isWithin($0, candidate) }
                if isInside, !swallowsPath {
                    kept.append(candidate)
                }
            }
            return Array(kept.prefix(8))
        }
        let library = home + "/Library"
        let nested = roots.filter { $0.hasPrefix(library + "/") }
        var shared = roots.filter { !nested.contains($0) }
        var plans: [StreamPlan] = []
        if shared.contains(home) {
            var children: [String] = []
            for child in homeChildren
                where !children.contains(child) && !excluded.contains(where: { isWithin(child, $0) })
            {
                children.append(child)
            }
            let covered = shared.filter { root in root == home || children.contains { isWithin(root, $0) } }
            shared.removeAll(where: covered.contains)
            if !children.isEmpty {
                plans.append(StreamPlan(
                    paths: children, exclusions: exclusions(for: children, candidates: excluded), roots: covered,
                    watchesHomeChildren: true
                ))
            }
        }
        if !shared.isEmpty {
            plans.append(StreamPlan(
                paths: shared, exclusions: exclusions(for: shared, candidates: [library] + excluded), roots: shared
            ))
        }
        if !nested.isEmpty {
            plans.append(StreamPlan(paths: nested, exclusions: exclusions(for: nested, candidates: excluded),
                                    roots: nested))
        }
        return plans
    }

    /// Home's top-level folders that are indexed, sorted: not `Library`, not
    /// dot-named or `UF_HIDDEN` (the scanner skips both), not a symlink (never
    /// followed), and not excluded.
    nonisolated static func visibleHomeDirectories(in home: String, policy: FileIndexPathPolicy) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? []
        return names.sorted().compactMap { name in
            guard !name.hasPrefix("."), name != "Library" else { return nil }
            let path = (home + "/" + name).precomposedStringWithCanonicalMapping
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_flags & UInt32(UF_HIDDEN) == 0,
                  policy.owner(ofPath: path) != nil
            else { return nil }
            return path
        }
    }

    /// The directory treated as `~` when planning streams.
    var watchedHome: String {
        self.homeOverride ?? self.pathPolicy.home
    }

    /// Starts the streams. `since` replays history from a saved event ID; its
    /// end is signalled by `kFSEventStreamEventFlagHistoryDone`. Events are
    /// delivered on a private serial queue and filtered there, so the main
    /// actor hears about a callback only if something in it can matter.
    func watch(_ roots: [URL], since: UInt64? = nil) {
        let home = self.watchedHome
        let rootPaths = roots.map(\.path)
        let watchesHome = rootPaths.contains(home)
        let children = watchesHome ? Self.visibleHomeDirectories(in: home, policy: self.pathPolicy) : []
        let sinceWhen = since.map { FSEventStreamEventId($0) } ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        self.homeStreamStartID = since == nil ? FSEventsGetCurrentEventId() : sinceWhen
        let plans = Self.streamPlans(
            roots: rootPaths, home: home, homeChildren: children, excluded: self.pathPolicy.excludedPaths
        )
        for plan in plans {
            guard let stream = self.startStream(plan, since: sinceWhen, countsHistory: true) else { continue }
            if plan.watchesHomeChildren {
                self.homeStream = stream
            }
            if since != nil {
                self.pendingHistoryStreams += 1
            }
        }
        self.homeStreamDirectories = children
        if watchesHome {
            self.startHomeSource(home)
        }
    }

    private func startStream(_ plan: StreamPlan, since: FSEventStreamEventId,
                             countsHistory: Bool) -> FSEventStreamRef?
    {
        let sink = FileIndexEventSink(
            filter: FileIndexEventFilter(policy: self.pathPolicy), generation: self.lifecycleGeneration,
            roots: plan.roots, countsHistory: countsHistory
        ) { [weak self] batch, generation in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(batch, generation: generation) }
            }
        }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(sink).toOpaque(),
            retain: FileIndexEventSink.retain,
            release: FileIndexEventSink.release,
            copyDescription: nil
        )
        guard let stream = FSEventStreamCreate(
            nil, FileIndexEventSink.callback, &context, plan.paths as CFArray, since, 2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot |
                kFSEventStreamCreateFlagFileEvents)
        ) else { return nil }
        if !plan.exclusions.isEmpty {
            _ = FSEventStreamSetExclusionPaths(stream, plan.exclusions as CFArray)
        }
        FSEventStreamSetDispatchQueue(stream, self.eventQueue)
        FSEventStreamStart(stream)
        self.eventStreams.append(stream)
        return stream
    }

    private func stopStream(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    /// Watches home's own directory entries. FSEvents no longer sees home
    /// itself, so a top-level file, or a folder appearing or going away, is
    /// noticed here.
    private func startHomeSource(_ home: String) {
        let descriptor = open(home, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main
        )
        let generation = self.lifecycleGeneration
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.homeDirectoryChanged(generation: generation) }
        }
        source.setCancelHandler { close(descriptor) }
        self.homeSource = source
        source.resume()
    }

    /// Home's entries changed: reconcile its own listing (which also discovers
    /// a new folder recursively), and re-aim the home stream if the set of
    /// folders it should watch changed.
    func homeDirectoryChanged(generation: Int) {
        guard !self.isStopped, generation == self.lifecycleGeneration else { return }
        let home = self.watchedHome
        self.enqueueChange(home, scope: .children)
        self.restartHomeStreamIfNeeded()
        if !self.dirtyPaths.isEmpty {
            self.scheduleRefresh()
        }
    }

    /// Swaps the home stream for one over home's current folders. The new
    /// stream replays from the old one's last event so nothing in the folders
    /// both watch falls into the gap; events inside a brand-new folder before
    /// it is watched are covered by the recursive discovery its arrival
    /// triggers. Waits out a pending history replay, whose `HistoryDone` the
    /// old stream still owes.
    func restartHomeStreamIfNeeded() {
        let children = Self.visibleHomeDirectories(in: self.watchedHome, policy: self.pathPolicy)
        guard children != self.homeStreamDirectories else {
            self.homeStreamNeedsRestart = false
            return
        }
        guard self.pendingHistoryStreams == 0 else {
            self.homeStreamNeedsRestart = true
            return
        }
        self.homeStreamNeedsRestart = false
        var resumeID = self.homeStreamStartID
        if let old = self.homeStream {
            let latest = FSEventStreamGetLatestEventId(old)
            if latest != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                resumeID = latest
            }
            self.eventStreams.removeAll { $0 == old }
            self.homeStream = nil
            self.stopStream(old)
        }
        let plans = Self.streamPlans(
            roots: self.activeRoots.map(\.path), home: self.watchedHome, homeChildren: children,
            excluded: self.pathPolicy.excludedPaths
        )
        if let plan = plans.first(where: \.watchesHomeChildren) {
            self.homeStream = self.startStream(plan, since: resumeID, countsHistory: false)
        }
        self.homeStreamDirectories = children
        self.homeStreamStartID = resumeID
    }

    func stopWatching() {
        for stream in self.eventStreams {
            self.stopStream(stream)
        }
        self.eventStreams.removeAll()
        self.pendingHistoryStreams = 0
        self.homeStream = nil
        self.homeStreamDirectories = []
        self.homeStreamNeedsRestart = false
        self.homeSource?.cancel()
        self.homeSource = nil
    }

    /// The main-actor half of the FSEvents callback: one call per callback,
    /// carrying only events the off-main filter could not rule out.
    func handle(_ batch: FileIndexEventBatch, generation: Int) {
        guard !self.isStopped, generation == self.lifecycleGeneration else { return }
        if batch.historyDone, self.pendingHistoryStreams > 0 {
            self.pendingHistoryStreams -= 1
            if self.pendingHistoryStreams == 0, self.homeStreamNeedsRestart {
                self.restartHomeStreamIfNeeded()
            }
        }
        if batch.lost {
            self.enqueueRoots(batch.affectedRoots)
            self.scheduleLossRecovery()
        } else {
            self.enqueueEvents(batch.paths, flags: batch.flags)
        }
        if self.dirtyPaths.isEmpty {
            self.checkpointProgressIfIdle()
        } else {
            self.scheduleRefresh()
        }
    }

    /// FSEvents drops events (`UserDropped`) during bursts such as a build,
    /// and the only safe recovery is rescanning the stream's roots, which for
    /// a home root is hundreds of thousands of entries. Drops arrive
    /// repeatedly while the burst lasts, so recovery waits for the stream to
    /// stay quiet: each drop pushes a not-yet-started refresh back by
    /// `lossQuietPeriod`, but never beyond `lossMaximumDelay` after the first
    /// drop, so a burst that never ends still gets its rescan.
    ///
    /// A drop during a pass is recorded but can't postpone the pass already
    /// running; that pass calls back here when it finishes
    /// (`scheduleFollowUpRefresh`).
    func scheduleLossRecovery(now: ContinuousClock.Instant = .now) {
        guard !self.isStopped else { return }
        let firstLoss = self.pendingLossSince ?? now
        self.pendingLossSince = firstLoss
        guard !self.isIndexing else { return }
        let deadline = firstLoss + Self.lossMaximumDelay
        guard now < deadline else {
            // The burst outlasted the cap: let the waiting rescan run, or
            // start one if none is waiting.
            self.scheduleRefresh(delay: .seconds(1))
            return
        }
        self.refreshTask?.cancel()
        self.refreshTask = nil
        self.scheduleRefresh(delay: min(Self.lossQuietPeriod, deadline - now))
    }

    static let lossQuietPeriod: Duration = .seconds(30)
    static let lossMaximumDelay: Duration = .seconds(120)
}
