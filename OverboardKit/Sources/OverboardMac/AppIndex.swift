import AppKit
import OverboardCore

/// In-memory index of installed applications. A directory scan of the
/// canonical app folders is a few milliseconds for a few hundred bundles —
/// fast enough to make app rows instant, unlike NSMetadataQuery, and it
/// enables matching Spotlight can't do (initials, user aliases).
public final class AppIndex {
    public nonisolated struct Entry: Sendable, Equatable {
        public let name: String
        public let url: URL
    }

    private let cache: ScanCache<Entry>

    public init(scanner: (@Sendable () async -> [Entry])? = nil) {
        self.cache = ScanCache(scanner: scanner ?? {
            await Task.detached(priority: .utility) { AppIndex.scan() }.value
        })
    }

    public func entries() async -> [Entry] {
        await self.cache.read()
    }

    /// Starts a background scan when the cache is cold or stale, so the first
    /// query doesn't wait for one.
    public func warm() {
        self.cache.warm()
    }

    private nonisolated static func scan() -> [Entry] {
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
        ]
        var entries: [Entry] = []
        var seen = Set<String>()
        for root in roots {
            for url in self.contents(of: root) {
                if url.pathExtension == "app" {
                    if seen.insert(url.path).inserted {
                        entries.append(Entry(name: url.deletingPathExtension().lastPathComponent, url: url))
                    }
                } else if url.hasDirectoryPath {
                    // One level of vendor folders ("/Applications/Adobe …/").
                    for nested in self.contents(of: url) where nested.pathExtension == "app" {
                        if seen.insert(nested.path).inserted {
                            entries.append(Entry(name: nested.deletingPathExtension().lastPathComponent, url: nested))
                        }
                    }
                }
            }
        }
        return entries
    }

    private nonisolated static func contents(of directory: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
    }
}

/// Instant launcher rows for applications: AppMatcher decides what a query
/// hits (prefix, initials like "sm", substring, or a user alias).
public struct AppSearchProvider: LauncherProvider {
    public var searchScopes: Set<LauncherScope> {
        [.all, .apps]
    }

    private let index: AppIndex
    private let limit: Int
    private let aliases: @Sendable () -> [String: String]

    public init(index: AppIndex, limit: Int = 5, aliases: @escaping @Sendable () -> [String: String] = { [:] }) {
        self.index = index
        self.limit = limit
        self.aliases = aliases
    }

    public func results(for query: String) async -> [LauncherResult] {
        await self.results(for: query, context: LauncherSearchContext())
    }

    public func results(for query: String, context: LauncherSearchContext) async -> [LauncherResult] {
        // ":"/">"-prefixed queries are commands — don't surface apps for them.
        guard !LauncherQuery.isCommandLike(query) else { return [] }
        guard !query.isEmpty else {
            return await self.index.entries().sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .map { .app(
                    name: $0.name,
                    url: $0.url
                ) }
        }
        let entries = await self.index.entries()
        let ranked = AppMatcher.rank(
            query: query,
            names: entries.map(\.name),
            aliases: self.aliases(),
            limit: entries.count
        )
        let rows = ranked.map { LauncherResult.app(name: entries[$0].name, url: entries[$0].url) }
        return Array(context.sorted(rows, query: query, aliases: self.aliases()).prefix(self.limit))
    }
}
