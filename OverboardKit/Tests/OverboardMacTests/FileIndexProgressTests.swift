import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct FileIndexProgressTests {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return FileMetadataScanner.canonicalURL(root)
    }

    private func scanning(_ index: FileNameIndex, roots: [URL], exclusions: [String] = [],
                          scans: ProgressScanCounter) -> FileIndexService
    {
        FileIndexService(
            index: index, roots: roots, exclusions: exclusions,
            operations: FileIndexOperations(scan: { _ in await scans.scan() })
        )
    }

    @Test func relaunchWithSavedProgressSkipsTheFullScan() async throws {
        let root = try self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try FileNameIndex()
        let scans = ProgressScanCounter()
        let first = self.scanning(index, roots: [root], scans: scans)
        first.start()
        await first.scanTask?.value
        first.stop()
        #expect(await scans.count == 1)
        #expect(try await index.scanStates().map(\.root) == [root.path])

        let second = self.scanning(index, roots: [root], scans: scans)
        second.start()
        defer { second.stop() }
        await second.scanTask?.value
        #expect(await scans.count == 1)
        #expect(!second.isIndexing)
        #expect(second.status.contains("ready"))
    }

    @Test func changedRootsOrExclusionsInvalidateSavedProgress() async throws {
        let root = try self.root()
        let other = try self.root()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let index = try FileNameIndex()
        let scans = ProgressScanCounter()
        let first = self.scanning(index, roots: [root], scans: scans)
        first.start()
        await first.scanTask?.value
        first.stop()

        let changedExclusions = self.scanning(index, roots: [root], exclusions: ["build"], scans: scans)
        changedExclusions.start()
        await changedExclusions.scanTask?.value
        changedExclusions.stop()
        #expect(await scans.count == 2)

        // Adding a root changes the configuration, so even the old root rescans.
        let changedRoots = self.scanning(index, roots: [root, other], exclusions: ["build"], scans: scans)
        changedRoots.start()
        await changedRoots.scanTask?.value
        changedRoots.stop()
        #expect(await scans.count == 4)
    }

    @Test func clearingRebuildAlwaysScansAndFailedScansLeaveNoProgress() async throws {
        let root = try self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try FileNameIndex()
        let scans = ProgressScanCounter()
        let service = self.scanning(index, roots: [root], scans: scans)
        service.start()
        await service.scanTask?.value
        service.rebuild(clear: true)
        await service.scanTask?.value
        service.stop()
        #expect(await scans.count == 2)

        let failing = try FileIndexService(
            index: FileNameIndex(), roots: [root],
            operations: FileIndexOperations(scan: { _ in ["\(root.path): Couldn\u{2019}t read this location."] })
        )
        failing.start()
        await failing.scanTask?.value
        failing.stop()
        #expect(try await failing.index?.scanStates().isEmpty == true)
    }

    @Test func partiallyResumedLaunchOnlyScansRootsWithoutProgress() async throws {
        let root = try self.root()
        let other = try self.root()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let index = try FileNameIndex()
        let scans = ProgressScanCounter()
        let first = self.scanning(index, roots: [root, other], scans: scans)
        first.start()
        await first.scanTask?.value
        first.stop()
        #expect(await scans.count == 2)
        try await index.clearScanState(root: other.path)

        let second = self.scanning(index, roots: [root, other], scans: scans)
        second.start()
        defer { second.stop() }
        await second.scanTask?.value
        #expect(await scans.count == 3)
    }

    @Test func resumePointsRequireMatchingDeviceConfigAgeAndAPastEventID() {
        let root = URL(fileURLWithPath: "/fixture/root", isDirectory: true)
        let now = Date()
        func state(device: String = "DEVICE", config: String = "cfg", event: UInt64 = 10, age: TimeInterval = 60)
            -> FileIndexScanState
        {
            FileIndexScanState(root: root.path, deviceUUID: device, eventID: event, configHash: config,
                               completedAt: now.addingTimeInterval(-age))
        }
        func points(_ saved: FileIndexScanState) -> [String: UInt64] {
            FileIndexService.resumePoints(
                roots: [root], states: [saved], configHash: "cfg", now: now, currentEventID: 100,
                deviceUUID: { _ in "DEVICE" }
            )
        }
        #expect(points(state()) == [root.path: 10])
        #expect(points(state(device: "OTHER")).isEmpty)
        #expect(points(state(config: "changed")).isEmpty)
        #expect(points(state(event: 101)).isEmpty)
        #expect(points(state(age: FileIndexService.maxResumeAge + 1)).isEmpty)
    }

    @Test func configHashIsStableAndOrderIndependent() {
        let (first, second) = (URL(fileURLWithPath: "/fixture/a"), URL(fileURLWithPath: "/fixture/b"))
        let hash = FileIndexService.configHash(roots: [first, second], exclusions: ["x", "y"])
        #expect(hash == FileIndexService.configHash(roots: [second, first], exclusions: [" y", "x", ""]))
        #expect(hash != FileIndexService.configHash(roots: [first], exclusions: ["x", "y"]))
        #expect(hash != FileIndexService.configHash(roots: [first, second], exclusions: ["x"]))
    }

    @Test func dirtyOwnersTrackQueuedPathsThroughCoalescingAndConsumption() throws {
        let root = URL(fileURLWithPath: "/fixture", isDirectory: true)
        let nested = root.appendingPathComponent("nested", isDirectory: true)
        let service = try FileIndexService(index: FileNameIndex(), roots: [root, nested], operations: .init())
        service.activeRoots = [root, nested]
        service.enqueueChange("/fixture/a/one.txt")
        service.enqueueChange("/fixture/a/two.txt")
        service.enqueueChange("/fixture/nested/three.txt")
        #expect(service.dirtyOwners["/fixture/a/one.txt"] == "/fixture")
        #expect(service.dirtyOwners["/fixture/nested/three.txt"] == "/fixture/nested")
        service.enqueueChange("/fixture/a", scope: .subtree)
        #expect(service.dirtyOwners.keys.sorted() == ["/fixture/a", "/fixture/nested/three.txt"])
        #expect(Set(service.dirtyOwners.keys) == service.dirtyPaths)
        _ = service.consumeDirtyChanges()
        #expect(service.dirtyOwners.isEmpty)
    }

    @Test func failedEntryStatPreservesGoodChangesAndBlocksProgressAdvancement() async throws {
        let root = try self.root()
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        let nested = locked.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = try FileNameIndex(url: directory.appendingPathComponent("files.sqlite"))

        let service = FileIndexService(index: index, roots: [root], exclusions: [])
        service.start()
        defer { service.stop() }
        await service.scanTask?.value
        let initialEventID = try #require(try await index.scanStates().first?.eventID)

        let buried = nested.appendingPathComponent("buriedfile.txt")
        let sibling = root.appendingPathComponent("sibling.txt")
        try Data("hidden".utf8).write(to: buried)
        try Data("ok".utf8).write(to: sibling)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        service.enqueueChange(sibling.path, scope: .entry)
        service.enqueueChange(buried.path, scope: .entry)
        service.scheduleRefresh(delay: .zero)
        await service.refreshTask?.value

        #expect(try await index.search("sibling.txt").map(\.id).contains("file:" + sibling.path))
        #expect(!service.issues.isEmpty)
        #expect(service.isProgressBlocked)
        #expect(try await index.scanStates().isEmpty)

        service.lastCheckpoint = nil
        service.checkpointProgressIfIdle()
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await index.scanStates().isEmpty)
        _ = initialEventID
    }

    @Test func failedDirectoryDiscoveryRecoversOnChildrenReplayAndRelaunch() async throws {
        let root = try self.root()
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = try FileNameIndex(url: directory.appendingPathComponent("files.sqlite"))

        let service = FileIndexService(index: index, roots: [root], exclusions: [])
        service.start()
        defer { service.stop() }
        await service.scanTask?.value
        #expect(try await index.scanStates().map(\.root) == [root.path])

        // Create a newly discovered directory that is unreadable when `.children` runs.
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let buried = locked.appendingPathComponent("buriedfile.txt")
        try Data("secret".utf8).write(to: buried)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        service.enqueueChange(root.path, scope: .children)
        service.scheduleRefresh(delay: .zero)
        await service.refreshTask?.value
        #expect(service.isProgressBlocked)
        #expect(try await index.scanStates().isEmpty)
        #expect(try await index.search("buriedfile.txt").isEmpty)

        // Restore permissions: an in-session `.children` replay now recurses
        // into `locked` because the failed walk didn't mark it as known.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        service.enqueueChange(root.path, scope: .children)
        service.scheduleRefresh(delay: .zero)
        await service.refreshTask?.value
        #expect(try await index.search("buriedfile.txt").map(\.id).contains("file:" + buried.path))
    }
}

private actor ProgressScanCounter {
    private(set) var count = 0

    func scan() -> [String] {
        self.count += 1
        return []
    }
}
