import Foundation
import GRDB
@testable import OverboardCore
import Testing

/// Verifies the v6 partial indexes (`item_live_recent`, `item_live_kind`)
/// actually change SQLite's query plan for the query shapes `ClipStore`
/// issues in its real listings — not just that the indexes exist in the
/// schema. Each test's plan was captured once against a live SQLite build and
/// the assertions below are pinned to what actually holds; where SQLite still
/// prefers a scan (documented per test), that's asserted as the observed
/// baseline rather than silently ignored.
struct QueryPlanTests {
    private func makeQueue() throws -> DatabaseQueue {
        try OverboardDatabase.openInMemory()
    }

    private func seed(
        _ queue: DatabaseQueue,
        id: String,
        kind: String = "text",
        isPinned: Bool = false,
        deleted: Bool = false,
        lastUsedAt: Date = Date()
    ) throws {
        try queue.write { db in
            try db.execute(
                sql: """
                INSERT INTO item
                  (id, contentHash, kind, previewText, byteSize, isPinned, isSecret,
                   useCount, createdAt, lastUsedAt, updatedAt, deletedAt)
                VALUES (?, ?, ?, 'text', 1, ?, 0, 1, ?, ?, ?, ?)
                """,
                arguments: [
                    id, id, kind, isPinned, lastUsedAt, lastUsedAt, lastUsedAt,
                    deleted ? lastUsedAt : nil,
                ]
            )
        }
    }

    /// `EXPLAIN QUERY PLAN` rows, flattened to their `detail` text (SQLite's
    /// human-readable plan line, e.g. `"SEARCH item USING INDEX … (kind=?)"`).
    private func plan(
        _ queue: DatabaseQueue,
        sql: String,
        arguments: StatementArguments = StatementArguments()
    ) throws -> [String] {
        try queue.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments)
                .map { $0["detail"] as String }
        }
    }

    /// `recent()`'s query: `WHERE deletedAt IS NULL ORDER BY isPinned DESC,
    /// lastUsedAt DESC`. The filter benefits from `item_live_recent`
    /// (observed plan: `["SCAN item USING INDEX item_live_recent", "USE TEMP
    /// B-TREE FOR ORDER BY"]`), but the order leads with `isPinned`, which no
    /// live index covers, so SQLite still runs a top-N sort under the LIMIT.
    /// Documented as the observed baseline, not a claim it's fixed.
    @Test func recentQueryPlan() throws {
        let queue = try makeQueue()
        for index in 0 ..< 20 {
            try self.seed(queue, id: "item-\(index)")
        }

        let sql = "SELECT * FROM item WHERE deletedAt IS NULL ORDER BY \(ClipStore.chronologicalOrderSQL) LIMIT ?"
        let plan = try self.plan(queue, sql: sql, arguments: [100])

        #expect(plan.contains { $0.contains("USING INDEX item_live_recent") }, "plan: \(plan)")
        // Documents the pins-first sort caveat above; not a claim it's fixed.
        #expect(plan.contains { $0.contains("TEMP B-TREE") && $0.contains("ORDER BY") }, "plan: \(plan)")
    }

    /// `browseHistory`'s filters-only branch (a `kind:` search with no free
    /// text): `WHERE deletedAt IS NULL AND isSecret = 0 AND kind = ? ORDER BY
    /// isPinned DESC, lastUsedAt DESC`. Observed plan: `["SEARCH item USING
    /// INDEX item_live_kind (kind=?)", "USE TEMP B-TREE FOR ORDER BY"]` — the
    /// index narrows to the kind's live rows without a table scan; pins-first
    /// ordering then sorts just those, as in `recentQueryPlan`.
    @Test func browseHistoryKindFilterQueryPlan() throws {
        let queue = try makeQueue()
        for index in 0 ..< 20 {
            try self.seed(queue, id: "item-\(index)", kind: index.isMultiple(of: 2) ? "text" : "image")
        }

        let sql = """
        SELECT item.* FROM item WHERE item.deletedAt IS NULL AND item.isSecret = 0 AND item.kind = ? \
        ORDER BY \(ClipStore.chronologicalOrderSQL) LIMIT ?
        """
        let plan = try self.plan(queue, sql: sql, arguments: ["text", 200])

        #expect(plan.contains { $0.contains("USING INDEX item_live_kind") }, "plan: \(plan)")
        #expect(!plan.contains { $0 == "SCAN item" }, "plan: \(plan)")
    }

    /// `purge`'s victim-selection query: a tombstone branch
    /// (`deletedAt IS NOT NULL`), unioned with the live-overflow branch
    /// (`deletedAt IS NULL AND isPinned = 0`, chronologically ordered `LIMIT`).
    /// Observed plan (SQLite 3.54, macOS 27): `["MERGE (UNION)", "LEFT", "SCAN
    /// item USING INDEX sqlite_autoindex_item_1", "RIGHT", "SCAN item USING
    /// INDEX sqlite_autoindex_item_1", "LIST SUBQUERY 2", "SCAN item USING
    /// INDEX item_live_recent", "CREATE BLOOM FILTER"]`.
    ///
    /// The tombstone branch can't use `item_live_recent`/`item_live_kind`:
    /// both are `WHERE deletedAt IS NULL` partial indexes, the opposite
    /// condition. That's inherent to a live-only partial index (tombstones
    /// are a small, transient fraction of the table between purges).
    ///
    /// What this test guards is the `LIMIT` subquery, the part that scales
    /// with history size: `isPinned = 0` fixes the order's leading key, so
    /// `item_live_recent`'s `lastUsedAt DESC` order satisfies it with no sort.
    @Test func purgeVictimSelectionQueryPlan() throws {
        let queue = try makeQueue()
        for index in 0 ..< 20 {
            try self.seed(queue, id: "item-\(index)")
        }

        let sql = """
        SELECT id FROM item WHERE deletedAt IS NOT NULL
        UNION
        SELECT id FROM item
        WHERE deletedAt IS NULL AND isPinned = 0 AND id NOT IN (
            SELECT id FROM item
            WHERE deletedAt IS NULL AND isPinned = 0
            ORDER BY \(ClipStore.chronologicalOrderSQL)
            LIMIT ?
        )
        """
        let plan = try self.plan(queue, sql: sql, arguments: [5])

        let liveRecentScans = plan.count(where: { $0.contains("USING INDEX item_live_recent") })
        #expect(liveRecentScans >= 1, "plan: \(plan)")
        #expect(!plan.contains { $0.contains("TEMP B-TREE") && $0.contains("ORDER BY") }, "plan: \(plan)")
    }
}
