import Darwin
import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

struct FileIndexIncrementalTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return FileMetadataScanner.canonicalURL(root)
    }

    @Test func directoryEntryRefreshDoesNotWalkItsChildren() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try FileNameIndex()
        let child = root.appendingPathComponent("unrelated.txt")
        try Data().write(to: child)
        _ = try await FileMetadataScanner.refresh(root, roots: [root], exclusions: [], index: index, scope: .entry)
        #expect(try await index.search("unrelated").isEmpty)
    }

    @Test func symlinkRefreshDoesNotIndexItsTarget() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target.txt")
        let link = root.appendingPathComponent("link.txt")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.refresh(link, roots: [root], exclusions: [], index: index, scope: .entry)
        #expect(try await index.count() == 0)
    }

    @Test func directoryReplacedByFileLosesItsDescendants() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("replaced", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("stale.txt"))
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: root.appendingPathComponent("replaced"))
        _ = try await FileMetadataScanner.refresh(folder, roots: [root], exclusions: [], index: index, scope: .entry)
        #expect(try await index.search("stale").isEmpty)
        #expect(try await index.search("replaced").count == 1)
    }

    @Test func childrenRefreshPreservesUntouchedDescendantsAndDiscoversNewTrees() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("untouched.txt")
        try Data().write(to: file)
        let oldDate = Date(timeIntervalSince1970: 1000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        let incoming = root.appendingPathComponent("incoming/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        try Data().write(to: incoming.appendingPathComponent("discovered.txt"))
        _ = try await FileMetadataScanner.refresh(root, roots: [root], exclusions: [], index: index, scope: .children)
        let result = try #require(try await index.search("untouched").first)
        guard case let .file(_, _, info) = result else { Issue.record("Expected a file"); return }
        #expect(info.modifiedAt == oldDate)
        #expect(try await index.search("discovered").count == 1)
    }

    @Test func childrenRefreshRemovesDeletedTreesAndReconcilesRenames() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let tree = root.appendingPathComponent("original/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Data().write(to: tree.appendingPathComponent("nested.txt"))
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        let moved = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: root.appendingPathComponent("original"), to: moved)
        _ = try await FileMetadataScanner.refresh(root, roots: [root], exclusions: [], index: index, scope: .children)
        #expect(try await index.search("original").isEmpty)
        #expect(try await index.search("nested").first?.id == "file:" + moved.appendingPathComponent("deep/nested.txt")
            .path)
        try FileManager.default.removeItem(at: moved)
        _ = try await FileMetadataScanner.refresh(root, roots: [root], exclusions: [], index: index, scope: .children)
        #expect(try await index.search("nested").isEmpty)
    }

    @Test func refreshBatchAppliesMixedEntryAndChildrenChangesConsistently() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folderA = root.appendingPathComponent("alpha", isDirectory: true)
        let folderB = root.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        for offset in 0 ..< 20 {
            try Data().write(to: folderA.appendingPathComponent("entry-\(offset).txt"))
            try Data().write(to: folderB.appendingPathComponent("child-\(offset).txt"))
        }
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        #expect(try await index.count() == 42)

        // Delete half of alpha via .entry, add new files via .entry, and delete
        // all of beta's files via .children in one batch.
        var changes: [FileIndexChange] = []
        for offset in 0 ..< 10 {
            let dead = folderA.appendingPathComponent("entry-\(offset).txt")
            try FileManager.default.removeItem(at: dead)
            changes.append(FileIndexChange(path: dead, scope: .entry))
        }
        for offset in 0 ..< 5 {
            let fresh = folderA.appendingPathComponent("fresh-\(offset).txt")
            try Data().write(to: fresh)
            changes.append(FileIndexChange(path: fresh, scope: .entry))
        }
        for offset in 0 ..< 20 {
            try FileManager.default.removeItem(at: folderB.appendingPathComponent("child-\(offset).txt"))
        }
        changes.append(FileIndexChange(path: folderB, scope: .children))

        let issues = try await FileMetadataScanner.refreshBatch(
            changes, roots: [root], exclusions: [], index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.count() == 17)
        let deadID = "file:" + folderA.appendingPathComponent("entry-0.txt").path
        let keptID = "file:" + folderA.appendingPathComponent("entry-15.txt").path
        let freshID = "file:" + folderA.appendingPathComponent("fresh-4.txt").path
        let deletedChildID = "file:" + folderB.appendingPathComponent("child-10.txt").path
        #expect(try await !index.search("entry-0.txt").map(\.id).contains(deadID))
        #expect(try await index.search("entry-15.txt").map(\.id).contains(keptID))
        #expect(try await index.search("fresh-4.txt").map(\.id).contains(freshID))
        #expect(try await !index.search("child-10.txt").map(\.id).contains(deletedChildID))
    }

    @Test func refreshBatchPreservesGoodChangesWhenOnePathIsUnreadable() async throws {
        let root = try self.fixture()
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let secret = locked.appendingPathComponent("denied.txt")
        try Data().write(to: secret)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        var changes: [FileIndexChange] = []
        for offset in 0 ..< 25 {
            let file = root.appendingPathComponent("good-\(offset).txt")
            try Data().write(to: file)
            changes.append(FileIndexChange(path: file, scope: .entry))
        }
        changes.append(FileIndexChange(path: secret, scope: .entry))

        let issues = try await FileMetadataScanner.refreshBatch(
            changes, roots: [root], exclusions: [], index: index
        )
        #expect(issues.count == 1)
        #expect(try await index.search("good-24.txt").map(\.id).contains(
            "file:" + root.appendingPathComponent("good-24.txt").path
        ))
        // Unreadable existing row stays intact rather than being deleted.
        #expect(try await index.search("denied.txt").map(\.id).contains("file:" + secret.path))
    }

    @Test func refreshBatchDoesNotResurrectChildUpsertRemovedByLaterChildrenRefresh() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("dir", isDirectory: true)
        let hidden = parent.appendingPathComponent("branch", isDirectory: true)
        let deep = hidden.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let leaf = deep.appendingPathComponent("ephemeral.txt")
        try Data("v1".utf8).write(to: leaf)

        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        #expect(try await index.search("ephemeral.txt").count == 1)

        // Modify the deep file, then hide its ancestor folder so `parent`'s
        // `.children` refresh removes `hidden` after `leaf` was buffered.
        try Data("v2".utf8).write(to: leaf)
        #expect(chflags(hidden.path, UInt32(UF_HIDDEN)) == 0)

        let issues = try await FileMetadataScanner.refreshBatch(
            [
                FileIndexChange(path: leaf, scope: .entry),
                FileIndexChange(path: parent, scope: .children),
            ],
            roots: [root],
            exclusions: [],
            index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.search("ephemeral.txt").isEmpty)
        #expect(try await index.search("branch").isEmpty)
    }

    @Test func refreshBatchPrunesCombiningCharacterDescendantUnderHiddenFolder() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("dir", isDirectory: true)
        let hidden = parent.appendingPathComponent("branch", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        let index = try FileNameIndex()
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)

        // A path component starting with a combining accent breaks Swift
        // String.hasPrefix(".../branch/") because `/` + U+0301 forms one
        // grapheme cluster, while SQLite compares UTF-8 bytes.
        let combiningDir = hidden.appendingPathComponent("\u{0301}nested", isDirectory: true)
        try FileManager.default.createDirectory(at: combiningDir, withIntermediateDirectories: true)
        let leaf = combiningDir.appendingPathComponent("ephemeral.txt")
        try Data("v1".utf8).write(to: leaf)
        #expect(chflags(hidden.path, UInt32(UF_HIDDEN)) == 0)

        let issues = try await FileMetadataScanner.refreshBatch(
            [
                FileIndexChange(path: leaf, scope: .entry),
                FileIndexChange(path: parent, scope: .children),
            ],
            roots: [root],
            exclusions: [],
            index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.search("ephemeral.txt").isEmpty)
        #expect(try await index.search("branch").isEmpty)
    }

    @Test func refreshBatchBatchesSiblingSubtreesAndReconcilesStaleEntries() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try FileNameIndex()
        // Pre-seed a stale file under dir-0 to verify deletion reconciliation.
        let dir0 = root.appendingPathComponent("dir-0", isDirectory: true)
        try FileManager.default.createDirectory(at: dir0, withIntermediateDirectories: true)
        let stale = dir0.appendingPathComponent("stale-old.swift")
        try Data().write(to: stale)
        _ = try await FileMetadataScanner.scan(root: root, exclusions: [], generation: "initial", index: index)
        try FileManager.default.removeItem(at: stale)

        var changes: [FileIndexChange] = []
        for offset in 0 ..< 40 {
            let folder = root.appendingPathComponent("dir-\(offset)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("item-\(offset).swift"))
            changes.append(FileIndexChange(path: folder, scope: .subtree))
        }

        let issues = try await FileMetadataScanner.refreshBatch(
            changes, roots: [root], exclusions: [], index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.count() == 80)
        #expect(try await index.search("stale-old.swift").isEmpty)
        #expect(try await index.search("item-39.swift").map(\.id).contains(
            "file:" + root.appendingPathComponent("dir-39/item-39.swift").path
        ))
    }
}
