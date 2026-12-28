import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

@Suite(.timeLimit(.minutes(1)))
struct FileIndexRefreshEdgeCaseTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return FileMetadataScanner.canonicalURL(root)
    }

    @Test func outerSubtreeWalkPreservesPendingNestedRootUpserts() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = root.appendingPathComponent("parent", isDirectory: true)
        let nested = parent.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let lost = nested.appendingPathComponent("lost.txt")
        try Data("keep".utf8).write(to: lost)
        let gitignore = parent.appendingPathComponent(".gitignore")
        try Data("*.tmp\n".utf8).write(to: gitignore)

        let index = try FileNameIndex()
        let roots = [root, nested]
        let issues = try await FileMetadataScanner.refreshBatch(
            [
                FileIndexChange(path: nested, scope: .children),
                FileIndexChange(path: parent, scope: .subtree),
            ],
            roots: roots,
            exclusions: [],
            index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.search("lost.txt").map(\.id).contains("file:" + lost.path))
    }

    @Test func caseOnlyDirectoryRenameDoesNotCreateDuplicateSubtrees() async throws {
        let root = try self.fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let lower = root.appendingPathComponent("foo", isDirectory: true)
        let upper = root.appendingPathComponent("FOO", isDirectory: true)
        try FileManager.default.createDirectory(at: lower, withIntermediateDirectories: true)
        try Data("content".utf8).write(to: lower.appendingPathComponent("name.txt"))
        try FileManager.default.moveItem(at: lower, to: upper)

        // Only verify case-only rename deduplication on case-insensitive volumes.
        guard FileManager.default.fileExists(atPath: lower.path) else { return }

        let index = try FileNameIndex()
        let issues = try await FileMetadataScanner.refreshBatch(
            [
                FileIndexChange(path: lower, scope: .subtree),
                FileIndexChange(path: upper, scope: .subtree),
            ],
            roots: [root],
            exclusions: [],
            index: index
        )
        #expect(issues.isEmpty)
        #expect(try await index.count() == 2)
        #expect(try await index.search("name.txt").map(\.id) == [
            "file:" + upper.appendingPathComponent("name.txt").path,
        ])
    }
}
