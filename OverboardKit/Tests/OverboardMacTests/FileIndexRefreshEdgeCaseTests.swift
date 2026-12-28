import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

@Suite(.serialized, .timeLimit(.minutes(1)))
struct FileIndexRefreshEdgeCaseTests {
    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return FileMetadataScanner.canonicalURL(root)
    }

    /// Runs bulk fixture file creation off Swift's cooperative thread pool so
    /// parallel timing-sensitive tests aren't starved on small CI runners.
    private func createEmptyFiles(count: Int, prefix: String, in directory: URL) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                for offset in 0 ..< count {
                    let path = directory.appendingPathComponent("\(prefix)-\(offset).txt").path
                    FileManager.default.createFile(atPath: path, contents: nil)
                }
                continuation.resume()
            }
        }
    }

    private func removeInBackground(_ url: URL) {
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: url)
        }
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

    @Test @MainActor
    func caseResolvedNestedRootFailureInvalidatesNestedRootProgress() async throws {
        let parent = try self.fixture()
        let nested = parent.appendingPathComponent("NESTED", isDirectory: true)
        let lowerNested = parent.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let outer = nested.appendingPathComponent("outer", isDirectory: true)
        let locked = outer.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: parent)
        }
        guard FileManager.default.fileExists(atPath: lowerNested.path) else { return }

        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let index = try FileNameIndex(url: dbDir.appendingPathComponent("files.sqlite"))

        let first = FileIndexService(index: index, roots: [parent, nested], exclusions: [])
        first.start()
        await first.scanTask?.value
        #expect(try await Set(index.scanStates().map(\.root)) == Set([parent.path, nested.path]))

        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let buried = locked.appendingPathComponent("buried.txt")
        try Data("hidden".utf8).write(to: buried)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        first.enqueueChange(lowerNested.path, scope: .children)
        first.scheduleRefresh(delay: .zero)
        await first.refreshTask?.value
        first.stop()

        let remainingRoots = try await Set(index.scanStates().map(\.root))
        #expect(!remainingRoots.contains(nested.path))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        let second = FileIndexService(index: index, roots: [parent, nested], exclusions: [])
        second.start()
        defer { second.stop() }
        await second.scanTask?.value
        #expect(try await index.search("buried.txt").map(\.id).contains("file:" + buried.path))
    }

    @Test @MainActor
    func cancellationAfterPartialDiscoveryCommitStillClearsScanState() async throws {
        let root = try self.fixture()
        let outer = root.appendingPathComponent("outer", isDirectory: true)
        let locked = outer.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let index = try FileNameIndex(url: dbDir.appendingPathComponent("files.sqlite"))

        let committedGate = LifecycleReadGate<Void>()
        var operations = FileIndexOperations()
        operations.refreshBatch = { request in
            let failures = try await FileMetadataScanner.refreshBatch(
                request.changes, roots: request.roots, exclusions: request.exclusions, index: request.index
            )
            await committedGate.read()
            return failures
        }
        let service = FileIndexService(index: index, roots: [root], exclusions: [], operations: operations)
        service.start()
        await service.scanTask?.value
        #expect(try await index.scanStates().map(\.root) == [root.path])

        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let buried = locked.appendingPathComponent("buried.txt")
        try Data("hidden".utf8).write(to: buried)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        service.enqueueChange(root.path, scope: .children)
        service.scheduleRefresh(delay: .zero)
        await committedGate.waitForReads(1)
        let refreshTask = service.refreshTask
        // Stop (cancelling `refreshTask`) AFTER partial discovery committed,
        // BEFORE `performRefresh` receives the returned failures.
        service.stop()
        await committedGate.release(returning: ())
        await refreshTask?.value

        #expect(try await index.scanStates().isEmpty)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        let relaunched = FileIndexService(index: index, roots: [root], exclusions: [])
        relaunched.start()
        defer { relaunched.stop() }
        await relaunched.scanTask?.value
        #expect(try await index.search("buried.txt").map(\.id).contains("file:" + buried.path))
    }

    @Test func cancellationAfterChunkedFlushBeforeFinalFlushClearsScanState() async throws {
        let root = try self.fixture()
        let big = root.appendingPathComponent("big", isDirectory: true)
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        defer { self.removeInBackground(root) }
        await self.createEmptyFiles(count: 2005, prefix: "f", in: big)
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let index = try FileNameIndex(url: dbDir.appendingPathComponent("files.sqlite"))
        try await index.saveScanState(FileIndexScanState(
            root: root.path, deviceUUID: "DEV", eventID: 10, configHash: "cfg"
        ))

        let task = Task {
            try await FileMetadataScanner.refreshBatch(
                [FileIndexChange(path: root, scope: .children)],
                roots: [root],
                exclusions: [],
                index: index
            )
        }
        // Wait until the first 2000-entry chunk lands, then cancel before final flush.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await index.count() >= 2000 {
                task.cancel()
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        _ = try? await task.value
        let count = try await index.count()
        if count < 2006 {
            #expect(try await index.scanStates().isEmpty)
        }
    }

    @Test func cancellationDuringRootSubtreeScanClearsScanState() async throws {
        let root = try self.fixture()
        defer { self.removeInBackground(root) }
        await self.createEmptyFiles(count: 2500, prefix: "r", in: root)
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }
        let index = try FileNameIndex(url: dbDir.appendingPathComponent("files.sqlite"))
        try await index.saveScanState(FileIndexScanState(
            root: root.path, deviceUUID: "DEV", eventID: 10, configHash: "cfg"
        ))

        let task = Task {
            try await FileMetadataScanner.refreshBatch(
                [FileIndexChange(path: root, scope: .subtree)],
                roots: [root],
                exclusions: [],
                index: index
            )
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await index.count() >= 2000 {
                task.cancel()
                break
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        _ = try? await task.value
        let count = try await index.count()
        if count < 2500 {
            #expect(try await index.scanStates().isEmpty)
        }
    }
}
