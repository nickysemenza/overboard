import Foundation
import GRDB
import NaturalLanguage
@testable import OverboardCore
import Testing

struct ClipboardBrowserTests {
    /// Ingests a plain-text clip, split out of the big test below to keep its
    /// body within the function-length limit.
    private func ingestText(
        _ text: String, sourceBundleID: String?, sourceAppName: String?, in store: ClipStore
    ) async throws -> ClipItem {
        try #require(await store.ingest(PasteboardSnapshot(
            reps: [.init(uti: WellKnownUTI.plainText, data: Data(text.utf8))],
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName
        )))
    }

    @Test func filtersBeforeLimitingAndPreservesOCRSearch() async throws {
        let database = try OverboardDatabase.openInMemory()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ClipStore(dbWriter: database, blobs: BlobStore(directory: directory))
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try await self.ingestText(
            "meeting notes", sourceBundleID: "notes", sourceAppName: "Notes", in: store
        )
        _ = try await self.ingestText(
            "meeting agenda", sourceBundleID: "browser", sourceAppName: "Browser", in: store
        )
        try await store.setPinned(id: first.id, true)
        let pngBase64 = """
        iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6\
        kgAAAABJRU5ErkJggg==
        """
        let png = try #require(Data(base64Encoded: pngBase64))
        let image = try #require(await store.ingest(PasteboardSnapshot(
            reps: [.init(uti: WellKnownUTI.png, data: png)],
            sourceBundleID: "notes",
            sourceAppName: "Notes"
        )))
        try await store.setPinned(id: image.id, true)
        try await store.attachRecognizedText(itemID: image.id, text: "unique OCR words")
        var filter = ClipboardFilter()
        filter.source = "Notes"
        filter.pinnedOnly = true
        filter.period = .today
        #expect(try await store.browseHistory("meeting", filter: filter, limit: 1).map(\.id) == [first.id])
        #expect(try await store.browseHistory("unique", filter: filter).map(\.id) == [image.id])
        filter.kind = .image
        #expect(try await store.browseHistory("", filter: filter).map(\.id) == [image.id])
        #expect(try await store.browseHistory("---").isEmpty)
        _ = try await self.ingestText("continue with cat", sourceBundleID: nil, sourceAppName: nil, in: store)
        #expect(try await store.search("c++").isEmpty)
        let cpp = try await self.ingestText("a c++ tutorial", sourceBundleID: nil, sourceAppName: nil, in: store)
        #expect(try await store.search("c++").map(\.id) == [cpp.id])
        #expect(try await store.browseHistory("c++").map(\.id) == [cpp.id])
        try await store.delete(id: image.id)
        #expect(try await store.browseHistory("unique").isEmpty)
    }

    @Test func distinctSourcesListsLiveNamedAppsAlphabetically() async throws {
        let database = try OverboardDatabase.openInMemory()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ClipStore(dbWriter: database, blobs: BlobStore(directory: directory))
        defer { try? FileManager.default.removeItem(at: directory) }
        for (text, app) in [("one", "Notes"), ("two", "alpha"), ("three", "Notes"), ("four", ""), ("five", nil)] {
            _ = try await self.ingestText(text, sourceBundleID: nil, sourceAppName: app, in: store)
        }
        let gone = try await self.ingestText("six", sourceBundleID: nil, sourceAppName: "Gone", in: store)
        try await store.delete(id: gone.id)

        #expect(try await store.distinctSources() == ["alpha", "Notes"])
        #expect(try await store.distinctSources(limit: 1) == ["alpha"])
    }

    /// Gives clips that share no word with the query the query's own sentence
    /// vector, so `semanticSearch` finds them at similarity 1 without relying
    /// on how the model scores paraphrases.
    @Test(.enabled(if: NLEmbedding.sentenceEmbedding(for: .english) != nil))
    func queryHistoryTopsUpWithFilteredSemanticMatches() async throws {
        let database = try OverboardDatabase.openInMemory()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try ClipStore(dbWriter: database, blobs: BlobStore(directory: directory))
        defer { try? FileManager.default.removeItem(at: directory) }
        let query = "harbor schedule"
        let lexical = try await self.ingestText(
            "harbor schedule draft",
            sourceBundleID: nil,
            sourceAppName: "Notes",
            in: store
        )
        let semantic = try await self.ingestText(
            "quarterly numbers",
            sourceBundleID: nil,
            sourceAppName: "Notes",
            in: store
        )
        let otherApp = try await self.ingestText(
            "budget sheet",
            sourceBundleID: nil,
            sourceAppName: "Browser",
            in: store
        )
        let vector = try EmbeddingCoder
            .encode(#require(NLEmbedding.sentenceEmbedding(for: .english)?.vector(for: query)))
        try await database.write { db in
            for id in [semantic.id, otherApp.id] {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO item_embedding (itemID, vector) VALUES (?, ?)",
                    arguments: [id, vector]
                )
            }
        }
        var filter = ClipboardFilter()
        filter.source = "Notes"

        #expect(try await store.queryHistory(query, filter: filter).map(\.id) == [lexical.id, semantic.id])
        #expect(try await store.queryHistory(query, filter: filter, includeSemantic: false).map(\.id) == [lexical.id])
        #expect(try await store.queryHistory(query, filter: filter, limit: 1).map(\.id) == [lexical.id])
    }
}
