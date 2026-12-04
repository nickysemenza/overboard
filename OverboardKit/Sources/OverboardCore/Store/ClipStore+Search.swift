import Foundation
import GRDB

/// A breakdown of the live (non-deleted) library, for the History settings tab.
public struct LibraryStats: Sendable {
    public struct KindCount: Sendable, Identifiable {
        public let kind: ItemKind
        public let count: Int
        public var id: ItemKind {
            self.kind
        }

        public init(kind: ItemKind, count: Int) {
            self.kind = kind
            self.count = count
        }
    }

    public struct SourceCount: Sendable, Identifiable {
        public let app: String
        public let count: Int
        public var id: String {
            self.app
        }

        public init(app: String, count: Int) {
            self.app = app
            self.count = count
        }
    }

    /// Live-item byte total for one content kind, for the storage breakdown bar.
    public struct KindBytes: Sendable, Identifiable {
        public let kind: ItemKind
        public let bytes: Int
        public var id: ItemKind {
            self.kind
        }

        public init(kind: ItemKind, bytes: Int) {
            self.kind = kind
            self.bytes = bytes
        }
    }

    public let total: Int
    /// Kinds with at least one item, most-frequent first.
    public let byKind: [KindCount]
    /// Top source apps by item count, most-frequent first.
    public let bySource: [SourceCount]
    /// Live-item byte totals per content kind, largest first, for the storage
    /// breakdown bar. `item.byteSize` is the capture-time sum of an item's
    /// representations; blobs are content-addressed and shared across items,
    /// and SQLite/FTS/embeddings add overhead, so this sum isn't "On disk" —
    /// the bar shows proportions of stored content, not an on-disk total.
    public let bytesByKind: [KindBytes]

    /// One-line library summary for the `:stats` launcher row, e.g.
    /// "1,234 items · 812 text · 96 links · 12 images". Shows the top kinds from
    /// `byKind` (already most-frequent first); no byte total.
    public var subtitle: String {
        var parts = [CountPhrase.string(self.total, of: String(localized: "item"))]
        for kindCount in self.byKind.prefix(3) {
            parts.append(kindCount.kind.countLabel(kindCount.count))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Queries

public extension ClipStore {
    func recent(limit: Int = 100) async throws -> [ClipItem] {
        try await self.dbWriter.read { db in
            try ClipItem
                .filter(sql: "deletedAt IS NULL")
                .order(sql: Self.chronologicalOrderSQL)
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Source apps of live items, alphabetical, for the clipboard browser's
    /// app filter: one query, where `libraryStats` runs four full scans.
    func distinctSources(limit: Int = 100) async throws -> [String] {
        try await self.dbWriter.read { db in
            try String.fetchAll(db, sql: """
            SELECT DISTINCT sourceAppName FROM item
            WHERE deletedAt IS NULL AND sourceAppName IS NOT NULL AND sourceAppName != ''
            ORDER BY sourceAppName COLLATE NOCASE LIMIT ?
            """, arguments: [limit])
        }
    }

    /// Counts of live items grouped by kind and by source app, plus byte
    /// totals per kind, for the History settings tab.
    func libraryStats(topSources: Int = 5) async throws -> LibraryStats {
        try await self.dbWriter.read { db in
            let total = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM item WHERE deletedAt IS NULL"
            ) ?? 0

            let byKind = try Row.fetchAll(
                db,
                sql: """
                SELECT kind, COUNT(*) AS c FROM item
                WHERE deletedAt IS NULL GROUP BY kind ORDER BY c DESC
                """
            ).compactMap { row -> LibraryStats.KindCount? in
                guard let raw: String = row["kind"], let kind = ItemKind(rawValue: raw)
                else { return nil }
                return LibraryStats.KindCount(kind: kind, count: row["c"])
            }

            let bySource = try Row.fetchAll(
                db,
                sql: """
                SELECT COALESCE(NULLIF(sourceAppName, ''), 'Unknown') AS app, COUNT(*) AS c
                FROM item WHERE deletedAt IS NULL GROUP BY app ORDER BY c DESC LIMIT ?
                """,
                arguments: [topSources]
            ).map { row in
                LibraryStats.SourceCount(app: row["app"], count: row["c"])
            }

            let bytesByKind = try Row.fetchAll(
                db,
                sql: """
                SELECT kind, SUM(byteSize) AS b FROM item
                WHERE deletedAt IS NULL GROUP BY kind ORDER BY b DESC
                """
            ).compactMap { row -> LibraryStats.KindBytes? in
                guard let raw: String = row["kind"], let kind = ItemKind(rawValue: raw)
                else { return nil }
                return LibraryStats.KindBytes(kind: kind, bytes: row["b"])
            }

            return LibraryStats(total: total, byKind: byKind, bySource: bySource, bytesByKind: bytesByKind)
        }
    }

    /// FTS search ranked by bm25 blended with recency. The query may carry
    /// `kind:` / `app:` / `category:` operators (see ParsedQuery). Unlike
    /// `browseHistory`, secrets stay listed, and a query with no searchable
    /// text or operators falls back to `recent`.
    func search(_ query: String, limit: Int = 100) async throws -> [ClipItem] {
        let state = self.searchSignposter.beginInterval("ClipStore.search")
        defer { self.searchSignposter.endInterval("ClipStore.search", state) }
        let parsed = ParsedQuery.parse(query)
        let match = FTSQuery.match(for: parsed.text)
        guard match != nil || parsed.hasFilters else { return try await self.recent(limit: limit) }
        let filters = Self.historyFilters(parsed: parsed, filter: ClipboardFilter(), includeSecrets: true)
        return try await self.fetchHistory(match: match, filters: filters, limit: limit)
    }

    /// Browser filters are applied before LIMIT, including OCR-backed FTS hits.
    /// Never lists secrets. Text with no searchable term ("---") matches
    /// nothing; no text at all is the filtered chronological listing.
    func browseHistory(_ query: String, filter: ClipboardFilter = ClipboardFilter(),
                       limit: Int = 200) async throws -> [ClipItem]
    {
        let parsed = ParsedQuery.parse(query)
        let match = FTSQuery.match(for: parsed.text)
        guard match != nil || parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let filters = Self.historyFilters(parsed: parsed, filter: filter, includeSecrets: false)
        return try await self.fetchHistory(match: match, filters: filters, limit: limit)
    }

    /// The clipboard-history query the drawer and the launcher share. No text
    /// and no filters is `recent` (pins first, secrets included, as the drawer
    /// lists them); anything else is `browseHistory`, topped up with
    /// on-device semantic matches FTS missed (`semanticSearch`, text of four
    /// or more characters) that pass the same filters. Never exceeds `limit`.
    func queryHistory(
        _ query: String,
        filter: ClipboardFilter = ClipboardFilter(),
        limit: Int = 100,
        includeSemantic: Bool = true
    ) async throws -> [ClipItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if filter == ClipboardFilter(), trimmed.isEmpty {
            return try await self.recent(limit: limit)
        }
        var results = try await self.browseHistory(trimmed, filter: filter, limit: limit)
        var parsed = ParsedQuery.parse(trimmed)
        guard includeSemantic, parsed.text.count >= 4, results.count < limit else { return results }
        // As in `browseHistory`'s SQL, the browser's kind filter overrides a typed `kind:`.
        parsed.kind = filter.kind ?? parsed.kind
        let seen = Set(results.map(\.id))
        let extras = await (try? self.semanticSearch(parsed.text, limit: 8)) ?? []
        results += extras
            .filter { !seen.contains($0.id) && parsed.matches($0) && filter.matches($0) }
            .prefix(limit - results.count)
        return results
    }

    /// WHERE clauses shared by `search` and `browseHistory`, with their
    /// arguments in bind order.
    private struct HistoryFilters {
        var conditions = ["item.deletedAt IS NULL"]
        /// Optional element type so `StatementArguments(_:)` resolves to the
        /// non-failable initializer without a contextual type to steer it.
        var arguments: [(any DatabaseValueConvertible)?] = []

        mutating func add(_ condition: String, _ values: (any DatabaseValueConvertible)?...) {
            self.conditions.append(condition)
            self.arguments += values
        }
    }

    /// Typed operators plus the browser's `filter`. The browser's kind wins
    /// over a typed `kind:`; `app:` matches name or bundle ID, `filter.source`
    /// the exact app name.
    private static func historyFilters(
        parsed: ParsedQuery, filter: ClipboardFilter, includeSecrets: Bool
    ) -> HistoryFilters {
        var filters = HistoryFilters()
        if !includeSecrets {
            filters.add("item.isSecret = 0")
        }
        if let literal = SearchMatcher.literalTerm(parsed.text) {
            filters.add("instr(LOWER(item.searchText), ?) > 0", literal)
        }
        if let kind = filter.kind ?? parsed.kind {
            filters.add("item.kind = ?", kind.rawValue)
        }
        if let source = filter.source {
            filters.add("item.sourceAppName = ?", source)
        }
        if let app = parsed.app {
            let needle = "%\(app.lowercased())%"
            filters.add("(LOWER(item.sourceAppName) LIKE ? OR LOWER(item.sourceBundleID) LIKE ?)", needle, needle)
        }
        if let category = parsed.category {
            filters.add("item.category = ?", category)
        }
        if let since = filter.period.cutoff() {
            filters.add("item.lastUsedAt >= ?", since)
        }
        if filter.pinnedOnly {
            filters.add("item.isPinned = 1")
        }
        return filters
    }

    /// FTS hits rank by bm25 blended with recency; without a match it is the
    /// filtered chronological listing.
    private func fetchHistory(match: String?, filters: HistoryFilters, limit: Int) async throws -> [ClipItem] {
        var arguments = filters.arguments
        let conditions = filters.conditions.joined(separator: " AND ")
        let sql: String
        if let match {
            arguments.insert(match, at: 0)
            sql = """
            SELECT item.* FROM item JOIN item_fts ON item_fts.rowid = item.rowid
            WHERE item_fts MATCH ? AND \(conditions)
            ORDER BY bm25(item_fts) + (julianday('now') - julianday(item.lastUsedAt)) * 0.05
            LIMIT ?
            """
        } else {
            sql = "SELECT item.* FROM item WHERE \(conditions) ORDER BY \(Self.chronologicalOrderSQL) LIMIT ?"
        }
        arguments.append(limit)
        // Bind before the closure so only the `Sendable` StatementArguments
        // crosses into GRDB's reader.
        let bound = StatementArguments(arguments)
        return try await self.dbWriter.read { db in
            try ClipItem.fetchAll(db, sql: sql, arguments: bound)
        }
    }

    /// FTS match excerpts for many items in one round trip — the launcher used
    /// to fetch these one row at a time (a per-row `.task`, dozens of
    /// concurrent SQLite calls while typing); it now batches every visible
    /// clip row into a single query.
    func matchExcerpts(itemIDs: [String], query: String) async throws -> [String: String] {
        guard !itemIDs.isEmpty, let match = FTSQuery.match(for: ParsedQuery.parse(query).text) else { return [:] }
        let placeholders = Array(repeating: "?", count: itemIDs.count).joined(separator: ",")
        return try await self.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT item.id AS id, snippet(item_fts, 0, '', '', ' … ', 18) AS excerpt
            FROM item_fts JOIN item ON item.rowid = item_fts.rowid
            WHERE item_fts MATCH ? AND item.id IN (\(placeholders)) AND item.isSecret = 0 AND item.deletedAt IS NULL
            """, arguments: StatementArguments([match] + itemIDs))
            var excerpts: [String: String] = [:]
            for row in rows {
                if let id: String = row["id"], let excerpt: String = row["excerpt"] {
                    excerpts[id] = excerpt
                }
            }
            return excerpts
        }
    }
}
