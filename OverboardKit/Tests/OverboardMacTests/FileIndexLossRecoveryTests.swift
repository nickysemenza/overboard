import CoreServices
import Foundation
import os
import OverboardCore
@testable import OverboardMac
import Testing

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct FileIndexLossRecoveryTests {
    @Test func repeatedDropsPostponeRecoveryButNotPastTheDeadline() throws {
        let service = try FileIndexService(
            index: FileNameIndex(), roots: [URL(fileURLWithPath: "/fixture", isDirectory: true)], operations: .init()
        )
        let first = ContinuousClock.now
        service.scheduleLossRecovery(now: first)
        let initial = try #require(service.refreshTask)
        service.scheduleLossRecovery(now: first + .seconds(20))
        let postponed = try #require(service.refreshTask)
        #expect(postponed != initial)
        #expect(initial.isCancelled)
        service.scheduleLossRecovery(now: first + FileIndexService.lossMaximumDelay)
        #expect(service.refreshTask == postponed, "a burst past the deadline must not push the rescan back again")
        #expect(service.pendingLossSince == first)
        service.stop()
    }

    /// A drop delivered while a refresh runs used to be enqueued and then
    /// forgotten: the finished pass saw dirty work and rescanned everything a
    /// second later, straight back into the burst that caused the drop.
    @Test func dropDuringAPassWaitsForTheQuietPeriodAfterItFinishes() async throws {
        let root = URL(fileURLWithPath: "/fixture", isDirectory: true)
        let gate = LifecycleReadGate<[String]>()
        let service = try FileIndexService(
            index: FileNameIndex(), roots: [root],
            operations: FileIndexOperations(refresh: { _ in await gate.read() })
        )
        service.activeRoots = [root]
        defer { service.stop() }
        service.enqueueChange("/fixture/changed.txt")
        service.scheduleRefresh(delay: .zero)
        await gate.waitForReads(1)
        #expect(service.isIndexing)
        let running = try #require(service.refreshTask)

        service.handle(FileIndexEventBatch(lost: true, affectedRoots: [root.path]),
                       generation: service.lifecycleGeneration)
        #expect(service.pendingLossSince != nil)
        #expect(service.refreshTask == running, "the pass in flight can't be postponed")

        await gate.release(returning: [])
        await running.value
        let recovery = try #require(service.refreshTask)
        #expect(recovery != running)
        #expect(service.scheduledRefreshDelay == FileIndexService.lossQuietPeriod)
        #expect(service.pendingLossSince != nil)
        #expect(service.dirtyScopes[root.path] == .subtree)
        #expect(await gate.count == 1)
    }

    @Test func dropOnOneStreamRescansOnlyTheRootsItCovers() throws {
        let home = URL(fileURLWithPath: "/fixture/home", isDirectory: true)
        let cloud = URL(fileURLWithPath: "/fixture/cloud", isDirectory: true)
        let drive = URL(fileURLWithPath: "/fixture/drive", isDirectory: true)
        let service = try FileIndexService(index: FileNameIndex(), roots: [home, cloud, drive], operations: .init())
        service.activeRoots = [home, cloud, drive]
        defer { service.stop() }
        service.handle(FileIndexEventBatch(lost: true, affectedRoots: [home.path]),
                       generation: service.lifecycleGeneration)
        #expect(service.dirtyPaths == [home.path])
        #expect(service.dirtyScopes[home.path] == .subtree)
        service.clearDirtyChanges()
        service.handle(FileIndexEventBatch(lost: true, affectedRoots: [cloud.path, drive.path]),
                       generation: service.lifecycleGeneration)
        #expect(service.dirtyPaths == [cloud.path, drive.path])
    }

    @Test func sinkStampsItsRootsAndDropsUncountedHistory() {
        let received = OSAllocatedUnfairLock<[FileIndexEventBatch]>(initialState: [])
        let policy = FileIndexPathPolicy(roots: [URL(fileURLWithPath: "/fixture/home", isDirectory: true)],
                                         exclusions: [])
        let sink = FileIndexEventSink(
            filter: FileIndexEventFilter(policy: policy), generation: 1, roots: ["/fixture/home"],
            countsHistory: false
        ) { batch, _ in received.withLock { $0.append(batch) } }
        sink.receive(paths: ["/fixture/home/a.txt"],
                     flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)], eventIDs: [7])
        sink.receive(paths: [""], flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)],
                     eventIDs: [8])
        let batches = received.withLock { $0 }
        #expect(batches.count == 2)
        #expect(batches[0].lost)
        #expect(batches[0].affectedRoots == ["/fixture/home"])
        #expect(!batches[1].historyDone, "a restarted stream's replay was never counted as pending")
    }
}
