import CoreServices
import Foundation

nonisolated struct FileIndexChange: Sendable {
    let path: URL
    let scope: FileIndexRefreshScope
}

extension FileIndexService {
    /// Maximum changes drained in one refresh pass. Matches the queue's
    /// compaction cap so an ordinary burst up to 512 paths lands in one
    /// batched SQLite transaction instead of 16 staggered passes.
    nonisolated static let maxChangesPerPass = 512

    func consumeDirtyChanges() -> [FileIndexChange] {
        let paths = self.dirtyPaths.sorted {
            self.dirtyOrder[$0, default: 0] < self.dirtyOrder[$1, default: 0]
        }.prefix(Self.maxChangesPerPass)
        return paths.map { path in
            let scope = self.dirtyScopes.removeValue(forKey: path) ?? .entry
            self.dirtyPaths.remove(path)
            self.dirtyOrder.removeValue(forKey: path)
            self.dirtyOwners.removeValue(forKey: path)
            return FileIndexChange(path: URL(fileURLWithPath: path, isDirectory: false), scope: scope)
        }
    }

    func clearDirtyChanges() {
        self.dirtyPaths.removeAll()
        self.dirtyScopes.removeAll()
        self.dirtyOrder.removeAll()
        self.dirtyOwners.removeAll()
        // The recovery a drop asked for was queued work; it went with it.
        self.pendingLossSince = nil
    }

    func enqueueChange(_ rawPath: String, subtree: Bool = false) {
        self.enqueueChange(rawPath, scope: subtree ? .subtree : .entry)
    }

    func enqueueChange(_ rawPath: String, scope: FileIndexRefreshScope) {
        guard !self.isStopped else { return }
        let url = URL(fileURLWithPath: rawPath, isDirectory: false).standardized
        let path = url.path.precomposedStringWithCanonicalMapping
        guard let root = self.pathPolicy.owner(of: url) else { return }
        if self.isCovered(path, scope: scope, owner: root.path) {
            return
        }
        self.coalesce(path, scope: scope, owner: root.path)
        if self.dirtyPaths.count > 512 {
            self.compactChanges(around: path, root: root)
        }
    }

    /// Whether an already-dirty ancestor (or the path itself) makes this change
    /// redundant. Only the path and its ancestors can cover it, so this walks
    /// the path upward through dictionary lookups instead of scanning every
    /// dirty path on every event.
    private func isCovered(_ path: String, scope: FileIndexRefreshScope, owner: String) -> Bool {
        var candidate = path
        while true {
            if self.dirtyPaths.contains(candidate), self.dirtyOwners[candidate] == owner,
               Self.covers(candidate, scope: self.dirtyScopes[candidate, default: .entry], path: path, scope: scope)
            {
                return true
            }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate || parent.isEmpty {
                return false
            }
            candidate = parent
        }
    }

    private static func covers(_ ancestor: String, scope: FileIndexRefreshScope,
                               path: String, scope requested: FileIndexRefreshScope) -> Bool
    {
        if path == ancestor {
            return scope.rawValue >= requested.rawValue
        }
        if scope == .subtree {
            return path.hasPrefix(ancestor + "/")
        }
        return scope == .children && requested == .entry && (path as NSString).deletingLastPathComponent == ancestor
    }

    private func coalesce(_ path: String, scope: FileIndexRefreshScope, owner: String) {
        var order = self.nextDirtyOrder
        for existing in self.dirtyPaths {
            guard Self.covers(path, scope: scope, path: existing,
                              scope: self.dirtyScopes[existing, default: .entry]),
                self.dirtyOwners[existing] == owner else { continue }
            order = min(order, self.dirtyOrder[existing, default: order])
            self.dirtyPaths.remove(existing)
            self.dirtyScopes.removeValue(forKey: existing)
            self.dirtyOrder.removeValue(forKey: existing)
            self.dirtyOwners.removeValue(forKey: existing)
        }
        self.dirtyPaths.insert(path)
        self.dirtyScopes[path] = scope
        self.dirtyOrder[path] = order
        self.dirtyOwners[path] = owner
        self.nextDirtyOrder += 1
    }

    /// Brings an overflowing queue back under its cap without ever turning
    /// into a recursive rescan of the root itself (for home, hundreds of
    /// thousands of entries) just because unrelated folders were both busy.
    /// In order of preference:
    /// 1. a shallow reconcile of the new path's parent, when siblings share it;
    /// 2. a recursive reconcile of the deepest folder below the root that the
    ///    new path shares with another queued change;
    /// 3. failing that, the busiest cluster elsewhere under the root;
    /// 4. a shallow reconcile of the root, when the root's own entries crowd
    ///    the queue.
    /// Changes scattered one per top-level folder can't be merged below the
    /// root, so they stay queued individually: the cap is a soft one, and
    /// that set is bounded by the root's top-level folders. Other roots are
    /// never promoted.
    private func compactChanges(around path: String, root: URL) {
        let owned = self.dirtyPaths.filter { self.dirtyOwners[$0] == root.path }
        if path != root.path {
            let parent = (path as NSString).deletingLastPathComponent
            let siblings = owned.filter {
                self.dirtyScopes[$0] == .entry && ($0 as NSString).deletingLastPathComponent == parent
            }
            if siblings.count > 1, self.pathPolicy.owner(of: URL(fileURLWithPath: parent, isDirectory: true)) == root {
                self.coalesce(parent, scope: .children, owner: root.path)
                return
            }
            var nearest = root.path
            for existing in owned where existing != path {
                var ancestor = parent
                while ancestor != root.path, existing != ancestor, !existing.hasPrefix(ancestor + "/") {
                    let next = (ancestor as NSString).deletingLastPathComponent
                    guard next != ancestor, next.count >= root.path.count else {
                        ancestor = root.path
                        break
                    }
                    ancestor = next
                }
                if ancestor.count > nearest.count {
                    nearest = ancestor
                }
            }
            if nearest != root.path {
                self.coalesce(nearest, scope: .subtree, owner: root.path)
                return
            }
        }
        if let cluster = Self.densestCluster(in: owned, below: root.path) {
            self.coalesce(cluster, scope: .subtree, owner: root.path)
            return
        }
        let direct = owned.filter {
            self.dirtyScopes[$0] == .entry && ($0 as NSString).deletingLastPathComponent == root.path
        }
        if direct.count > 1 {
            self.coalesce(root.path, scope: .children, owner: root.path)
        }
    }

    /// The folder strictly below `root` to collapse queued changes onto: the
    /// deepest one still holding at least half as many as the busiest, so the
    /// merge frees a real share of the queue without rescanning more than the
    /// burst touched. `nil` when no folder below the root holds two.
    private static func densestCluster(in paths: Set<String>, below root: String) -> String? {
        let prefix = root + "/"
        var counts: [String: Int] = [:]
        for path in paths {
            var ancestor = path
            while ancestor.hasPrefix(prefix) {
                counts[ancestor, default: 0] += 1
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
        }
        guard let busiest = counts.values.max(), busiest > 1 else { return nil }
        let threshold = max(2, busiest / 2)
        return counts.filter { $0.value >= threshold }.keys.max {
            ($0.count, $1) < ($1.count, $0)
        }
    }

    /// Re-queues, recursively, the roots a stream that dropped events covers.
    /// Roots fed by other streams lost nothing. An empty list (a stream that
    /// didn't say) falls back to every root.
    func enqueueRoots(_ paths: [String]) {
        guard !paths.isEmpty else {
            self.enqueueAllRoots()
            return
        }
        for root in self.activeRoots where paths.contains(root.path) {
            self.enqueueChange(root.path, scope: .subtree)
        }
    }

    /// Re-queues every root recursively: after dropped events the only safe
    /// assumption is that anything may have changed.
    func enqueueAllRoots() {
        for root in self.activeRoots {
            self.enqueueChange(root.path, scope: .subtree)
        }
    }

    func enqueueEvents(_ paths: [String], flags: [FSEventStreamEventFlags]) {
        if flags.contains(where: { $0 & FileIndexEventFilter.lostFlags != 0 }) {
            self.enqueueAllRoots()
            return
        }
        for (path, flags) in zip(paths, flags) {
            // Noise classification depends on ancestor rules. The file itself
            // is hidden/excluded, but changing it invalidates the subtree.
            if (path as NSString).lastPathComponent == ".gitignore" {
                self.enqueueChange((path as NSString).deletingLastPathComponent, scope: .subtree)
                continue
            }
            let scope = FileIndexEventFilter.scope(for: flags)
            self.enqueueChange(path, scope: scope)
            if scope == .subtree {
                // A parent scan intentionally skips separately owned roots.
                // Recovery for that parent must therefore enqueue them too.
                let prefix = URL(fileURLWithPath: path, isDirectory: true).standardized.path + "/"
                for root in self.activeRoots where root.path.hasPrefix(prefix) {
                    self.enqueueChange(root.path, scope: .subtree)
                }
            }
        }
    }
}
