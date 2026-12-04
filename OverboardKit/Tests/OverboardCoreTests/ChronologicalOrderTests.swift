import Foundation
import GRDB
@testable import OverboardCore
import Testing

/// Every clipboard listing and the retention purge share
/// `ClipStore.chronologicalOrderSQL`: pins first, then most recently used.
struct ChronologicalOrderTests {
    /// Retains the queue so the test can seed rows with controlled timestamps
    /// and use-counts (the public API always stamps `lastUsedAt` to "now").
    private func makeStore() throws -> (ClipStore, DatabaseQueue) {
        let queue = try OverboardDatabase.openInMemory()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("overboard-chronology-\(UUID().uuidString)", isDirectory: true)
        return try (ClipStore(dbWriter: queue, blobs: BlobStore(directory: dir)), queue)
    }

    private func seed(
        _ queue: DatabaseQueue,
        id: String,
        useCount: Int = 1,
        ageHours: Double,
        pinned: Bool = false
    ) throws {
        let when = Date().addingTimeInterval(-ageHours * 3600)
        let item = ClipItem(
            id: id, contentHash: id, kind: .text, previewText: id,
            sourceBundleID: nil, sourceAppName: nil, byteSize: 1,
            isPinned: pinned, useCount: useCount,
            createdAt: when, lastUsedAt: when, updatedAt: when
        )
        try queue.write { db in try item.insert(db) }
    }

    @Test func listingsPutPinsFirstThenStrictRecency() async throws {
        let (store, queue) = try makeStore()
        // Heavy reuse no longer lifts an older clip above a fresher one.
        try self.seed(queue, id: "fresh", ageHours: 0)
        try self.seed(queue, id: "frequent", useCount: 500, ageHours: 2)
        try self.seed(queue, id: "oldPinned", ageHours: 100, pinned: true)
        let expected = ["oldPinned", "fresh", "frequent"]

        #expect(try await store.recent().map(\.id) == expected)
        #expect(try await store.queryHistory("  ").map(\.id) == expected)
        #expect(try await store.search("kind:text").map(\.id) == expected)
        #expect(try await store.browseHistory("").map(\.id) == expected)
    }

    @Test func purgeKeepsWhatTheListShowsFirst() async throws {
        let (store, queue) = try makeStore()
        try self.seed(queue, id: "fresh", ageHours: 0)
        try self.seed(queue, id: "frequent", useCount: 500, ageHours: 2)
        try self.seed(queue, id: "oldPinned", ageHours: 100, pinned: true)

        try await store.purge(keepingLatest: 1)

        #expect(try await store.recent().map(\.id) == ["oldPinned", "fresh"])
    }
}
