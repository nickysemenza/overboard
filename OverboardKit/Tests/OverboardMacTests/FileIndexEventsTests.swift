import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

@MainActor
struct FileIndexEventsTests {
    /// Waits for index passes until `condition` holds, parking on the service's
    /// own reconcile signal rather than polling on a sleep. FSEvents can split
    /// one change across several deliveries, so this takes however many passes
    /// it takes rather than assuming the first one settles it; the suite's
    /// `.timeLimit` is what stops a dropped delivery from hanging forever.
    private func settles(
        _ service: FileIndexService, until condition: () async throws -> Bool
    ) async throws {
        while try await !condition() {
            await service.nextReconcile()
        }
    }

    /// The only real clock in this test: FSEvents delivery plus the refresh
    /// debounce is seconds of genuinely asynchronous OS work, so the limit is
    /// a failure deadline, not a wait.
    @Test(.timeLimit(.minutes(1)))
    func watchesCreationRenameAndDeletionWithoutManualRebuilds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try FileNameIndex()
        let service = FileIndexService(index: index, roots: [root], exclusions: [])
        service.start()
        // Parking before the first suspension point is what makes this
        // deterministic: `start()` only schedules the scan, so the signal
        // cannot land before this call registers for it.
        await service.nextReconcile()
        try #require(!service.isIndexing)

        let original = root.appendingPathComponent("created-fixture.txt")
        try Data("metadata only".utf8).write(to: original)
        try await self.settles(service) { try await index.search("created-fixture.txt").count == 1 }

        let renamed = root.appendingPathComponent("renamed-fixture.txt")
        try FileManager.default.moveItem(at: original, to: renamed)
        try await self.settles(service) {
            let old = try await index.search("created-fixture.txt")
            let new = try await index.search("renamed-fixture.txt")
            return old.isEmpty && new.count == 1
        }

        try FileManager.default.removeItem(at: renamed)
        try await self.settles(service) { try await index.search("renamed-fixture.txt").isEmpty }
    }

    /// Home is watched through its folders plus a vnode source on home
    /// itself; a temporary folder stands in for `~` so the test never
    /// depends on the host's home.
    @Test(.timeLimit(.minutes(2)))
    func homeFoldersAppearingAndDisappearingReAimTheHomeStream() async throws {
        let home = FileMetadataScanner.canonicalURL(
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        let existing = home.appendingPathComponent("Existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let index = try FileNameIndex()
        let service = FileIndexService(index: index, roots: [home], exclusions: [])
        service.homeOverride = home.path
        defer { service.stop() }
        service.start()
        await service.nextReconcile()
        try #require(!service.isIndexing)
        #expect(service.homeStreamDirectories == [existing.path])
        #expect(service.homeSource != nil)

        // Home's own entries reach the index through the vnode source: a
        // top-level file, and a new folder, which also joins the stream.
        try Data().write(to: home.appendingPathComponent("top-level-fixture.txt"))
        let arrived = home.appendingPathComponent("Arrived", isDirectory: true)
        try FileManager.default.createDirectory(at: arrived, withIntermediateDirectories: true)
        try await self.settles(service) {
            let indexed = try await index.search("top-level-fixture.txt").count == 1
            return indexed && service.homeStreamDirectories.contains(arrived.path)
        }
        #expect(service.homeStreamDirectories == [arrived.path, existing.path])

        // A file created in the new folder afterwards arrives as an event on
        // the restarted stream.
        try Data().write(to: arrived.appendingPathComponent("inside-arrived.txt"))
        try await self.settles(service) { try await index.search("inside-arrived.txt").count == 1 }

        try FileManager.default.removeItem(at: arrived)
        try await self.settles(service) {
            let gone = try await index.search("inside-arrived.txt").isEmpty
            return gone && !service.homeStreamDirectories.contains(arrived.path)
        }
        service.stop()
        #expect(service.homeSource == nil)
        #expect(service.eventStreams.isEmpty)
    }

    @Test func resumingHomeRootReconcilesOfflineTopLevelChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fakeHome = directory.appendingPathComponent("home", isDirectory: true)
        let docs = fakeHome.appendingPathComponent("Documents", isDirectory: true)
        let offlineDir = fakeHome.appendingPathComponent("ArrivedDir", isDirectory: true)
        let goneDir = fakeHome.appendingPathComponent("GoneDir", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: goneDir, withIntermediateDirectories: true)
        try Data().write(to: fakeHome.appendingPathComponent("offline-kept-top.txt"))
        try Data().write(to: fakeHome.appendingPathComponent("offline-removed-top.txt"))
        try Data().write(to: goneDir.appendingPathComponent("offline-gone-leaf.txt"))
        defer { try? FileManager.default.removeItem(at: directory) }

        let home = FileMetadataScanner.canonicalURL(fakeHome)
        let index = try FileNameIndex(url: directory.appendingPathComponent("files.sqlite"))

        let first = FileIndexService(index: index, roots: [home])
        first.homeOverride = home.path
        first.start()
        await first.scanTask?.value
        first.stop()
        #expect(try await index.search("offline-removed-top.txt").count == 1)
        #expect(try await index.search("offline-gone-leaf.txt").count == 1)

        // Make top-level changes directly in home while Overboard is stopped.
        try FileManager.default.removeItem(at: fakeHome.appendingPathComponent("offline-removed-top.txt"))
        try FileManager.default.removeItem(at: goneDir)
        try Data().write(to: fakeHome.appendingPathComponent("offline-added-top.txt"))
        try FileManager.default.createDirectory(at: offlineDir, withIntermediateDirectories: true)
        try Data().write(to: offlineDir.appendingPathComponent("offline-arrived-leaf.txt"))

        let second = FileIndexService(index: index, roots: [home])
        second.homeOverride = home.path
        second.start()
        defer { second.stop() }
        await second.scanTask?.value
        await second.refreshTask?.value

        #expect(try await index.search("offline-added-top.txt").count == 1)
        #expect(try await index.search("offline-arrived-leaf.txt").count == 1)
        #expect(try await index.search("offline-removed-top.txt").isEmpty)
        #expect(try await index.search("offline-gone-leaf.txt").isEmpty)
    }
}
