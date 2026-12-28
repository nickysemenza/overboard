import Foundation
import GRDB
@testable import OverboardCore
import Testing

struct FileNameIndexTests {
    private func entry(_ path: String, generation: String = "one",
                       availability: FileSearchInfo.Availability = .local) -> IndexedFile
    {
        IndexedFile(
            path: path,
            name: (path as NSString).lastPathComponent,
            root: "/fixture",
            generation: generation,
            availability: availability
        )
    }

    @Test func searchesNamesPathsTyposAndCloudMetadata() async throws {
        let index = try FileNameIndex()
        try await index.upsert([
            self.entry("/fixture/iCloud Drive/Wedding/2026 budget.xlsx", availability: .cloud),
            self.entry("/fixture/Work/budget.xlsx"), self.entry("/fixture/hello.txt"),
            self.entry("/fixture/notes.md"), self.entry("/fixture/UX/AB.pdf"), self.entry("/fixture/Café résumé.pdf"),
        ])
        let matches = try await index.search("wedding budget")
        #expect(matches.count == 1)
        guard case let .file(_, _, info) = matches.first else { Issue.record("Missing cloud file"); return }
        #expect(info.availability == .cloud)
        #expect(try await index.search("budegt").count == 2)
        #expect(try await index.search("nots").count == 1)
        #expect(try await index.search("cafe resume").count == 1)
        #expect(try await index.search("unrelated").isEmpty)
        #expect(try await index.search("ux ab").count == 1)
    }

    @Test func camelCaseWordsOutrankSubstrings() async throws {
        let index = try FileNameIndex()
        try await index.upsert([
            self.entry("/fixture/remodeling-view.txt"),
            self.entry("/fixture/UI/DrawerViewModel.swift"),
        ])
        let names = try await index.search("view model").compactMap { result -> String? in
            guard case let .file(name, _, _) = result else { return nil }
            return name
        }
        #expect(names == ["DrawerViewModel.swift", "remodeling-view.txt"])
    }

    @Test func scanReconciliationPreservesOtherRootsAndUnvisitedSubtrees() async throws {
        let index = try FileNameIndex()
        try await index.upsert([self.entry("/fixture/a/old.txt"), self.entry("/fixture/b/keep.txt")])
        try await index.beginScan("two")
        try await index.upsert([self.entry("/fixture/a/new.txt", generation: "two")], seenIn: "two")
        try await index.finishScan(root: "/fixture", generation: "two", under: "/fixture/a")
        #expect(try await index.search("old").isEmpty)
        #expect(try await index.search("keep").count == 1)
        #expect(try await index.search("new").count == 1)
    }

    @Test func childReconciliationUsesLiteralPathBoundaries() async throws {
        let index = try FileNameIndex()
        let parent = "/fixture/café_%"
        try await index.upsert([
            self.entry(parent), self.entry(parent + "/direct.txt"), self.entry(parent + "/nested/deep.txt"),
            self.entry(parent + "/nested.backup.txt"), self.entry(parent + "/nested0"),
            self.entry(parent + "/nested0.txt"),
            self.entry(parent + "-sibling/keep.txt"),
        ])
        #expect(try await index.children(under: parent, root: "/fixture").map(\.path) == [
            parent + "/direct.txt", parent + "/nested.backup.txt", parent + "/nested0", parent + "/nested0.txt",
        ])
        try await index.removeDescendants(under: parent)
        #expect(try await index.count() == 2)
        try await index.remove(under: parent)
        #expect(try await index.count() == 1)
        #expect(try await index.search("keep").count == 1)
    }

    @Test func unchangedRescanPerformsNoPersistentUpdatesAndStillReconciles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.sqlite")
        let index = try FileNameIndex(url: url)
        let audit = try DatabaseQueue(path: url.path)
        try await audit.write { db in
            try db.execute(sql: "CREATE TABLE file_update_audit (updates INTEGER NOT NULL)")
            try db.execute(sql: "INSERT INTO file_update_audit VALUES (0)")
            try db.execute(sql: """
            CREATE TRIGGER audit_file_update AFTER UPDATE ON file_entry BEGIN
                UPDATE file_update_audit SET updates = updates + 1;
            END;
            """)
        }

        try await index.upsert([self.entry("/fixture/report.pdf")])
        try await index.beginScan("two")
        try await index.upsert([self.entry("/fixture/report.pdf", generation: "two")], seenIn: "two")
        try await index.finishScan(root: "/fixture", generation: "two")
        let unchangedUpdates = try await audit.read { db in
            try Int.fetchOne(db, sql: "SELECT updates FROM file_update_audit")
        }
        #expect(unchangedUpdates == 0)

        try await index.beginScan("three")
        try await index.upsert([
            self.entry("/fixture/report.pdf", generation: "three", availability: .cloud),
        ], seenIn: "three")
        try await index.finishScan(root: "/fixture", generation: "three")
        let changedUpdates = try await audit.read { db in
            try Int.fetchOne(db, sql: "SELECT updates FROM file_update_audit")
        }
        #expect(changedUpdates == 1)
        guard case let .file(_, _, info) = try await index.search("report").first else {
            Issue.record("Updated file disappeared")
            return
        }
        #expect(info.availability == .cloud)

        try await index.beginScan("four")
        try await index.finishScan(root: "/fixture", generation: "four")
        #expect(try await index.count() == 0)
    }

    @Test func reopenedIndexRetainsMetadataAndCanRebuild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.sqlite")
        let first = try FileNameIndex(url: url)
        try await first.upsert([self.entry("/fixture/report.pdf")])
        let second = try FileNameIndex(url: url)
        #expect(try await second.search("report").count == 1)
        try await second.reset()
        #expect(try await second.count() == 0)
    }

    @Test func compactsOnceForPreexistingIndexes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.sqlite")
        let index = try FileNameIndex(url: url)
        let audit = try DatabaseQueue(path: url.path)
        func userVersion() async throws -> Int {
            try await audit.read { db in try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0 }
        }

        // A fresh index is stamped current and has nothing to reclaim.
        #expect(try await userVersion() == FileNameIndex.maintenanceVersion)
        #expect(try await index.compactIfNeeded() == false)

        // An index from before the stamp existed: compact exactly once, and
        // search must survive the VACUUM.
        try await audit.write { db in try db.execute(sql: "PRAGMA user_version = 0") }
        try await index.upsert([self.entry("/fixture/report.pdf"), self.entry("/fixture/stale.txt")])
        try await index.beginScan("two")
        try await index.upsert([self.entry("/fixture/report.pdf", generation: "two")], seenIn: "two")
        try await index.finishScan(root: "/fixture", generation: "two")
        #expect(try await index.compactIfNeeded() == true)
        #expect(try await userVersion() == FileNameIndex.maintenanceVersion)
        #expect(try await index.compactIfNeeded() == false)
        #expect(try await index.search("report").count == 1)
        #expect(try await index.search("stale").isEmpty)
    }

    @Test func applyChangesBatchesMutationsAndIdleCheckpointTruncatesWAL() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("files.sqlite")
        let index = try FileNameIndex(url: url)

        try await index.upsert([
            self.entry("/fixture/replaced"),
            self.entry("/fixture/replaced/old-child.txt"),
            self.entry("/fixture/deleted/gone.txt"),
            self.entry("/fixture/kept.txt"),
        ])
        try await index.applyChanges(
            upserts: [
                self.entry("/fixture/replaced", availability: .cloud),
                self.entry("/fixture/added.txt"),
            ],
            removeSubtrees: ["/fixture/deleted"],
            removeDescendantsOf: ["/fixture/replaced"]
        )

        #expect(try await index.search("old-child").isEmpty)
        #expect(try await index.search("gone").isEmpty)
        #expect(try await index.search("added").count == 1)
        #expect(try await index.search("kept").count == 1)
        #expect(try await index.search("replaced").count == 1)

        try await index.checkpointIfNeededWhenIdle()
        let walBytes = (try? FileManager.default.attributesOfItem(
            atPath: url.path + "-wal"
        )[.size] as? NSNumber)?.int64Value ?? 0
        #expect(walBytes == 0)
        // A second idle checkpoint with no new writes is a no-op.
        try await index.checkpointIfNeededWhenIdle()
    }

    @Test func retainRootsTransfersExistingEntriesToNewNestedRoot() async throws {
        let index = try FileNameIndex()
        let nestedPath = "/fixture/nested/report.txt"
        let outerPath = "/fixture/outer.txt"
        try await index.upsert([
            IndexedFile(path: outerPath, name: "outer.txt", root: "/fixture", generation: "g1"),
            IndexedFile(path: nestedPath, name: "report.txt", root: "/fixture", generation: "g1"),
        ])

        // Adding a nested root beneath `/fixture` transfers ownership of
        // existing rows inside it so subsequent scans reconcile the new root.
        try await index.retainRoots(["/fixture", "/fixture/nested"])
        try await index.beginScan("g2")
        try await index.finishScan(root: "/fixture/nested", generation: "g2")

        #expect(try await index.search("report.txt").isEmpty)
        #expect(try await index.search("outer.txt").count == 1)
    }
}
