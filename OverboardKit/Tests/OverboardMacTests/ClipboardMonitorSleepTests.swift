import AppKit
import OverboardCore
@testable import OverboardMac
import Testing

/// Polling pauses while the screens, the Mac, or the login session sleep, and
/// resumes (with an immediate capture) on wake. A private `NotificationCenter`
/// stands in for `NSWorkspace.shared.notificationCenter`, so these post the
/// real notification names without sleeping anything.
@MainActor
struct ClipboardMonitorSleepTests {
    private let board = NSPasteboard(name: .init("overboard-monitor-sleep-tests-\(UUID().uuidString)"))
    private let center = NotificationCenter()

    private func makeMonitor() -> ClipboardMonitor {
        ClipboardMonitor(pasteboard: self.board, workspaceNotificationCenter: self.center)
    }

    private func write(_ text: String) {
        self.board.clearContents()
        self.board.setString(text, forType: .string)
    }

    private func post(_ name: Notification.Name) {
        self.center.post(name: name, object: nil)
    }

    private func text(of snapshot: PasteboardSnapshot?) -> String? {
        snapshot?.reps.first { $0.uti == WellKnownUTI.plainText }.flatMap { String(bytes: $0.data, encoding: .utf8) }
    }

    @Test(arguments: ClipboardMonitor.pauseNotifications)
    func sleepNotificationPausesPollingAndDropsTicks(name: Notification.Name) {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        monitor.start()
        defer { monitor.stop() }
        #expect(monitor.isPolling)

        self.post(name)
        #expect(!monitor.isPolling)
        self.write("copied while asleep")
        // A tick that was already queued when the pause landed is dropped…
        #expect(!monitor.pollTick())
        // …leaving the change pending for the wake flush.
        #expect(self.text(of: monitor.capturePendingSnapshot()) == "copied while asleep")
    }

    @Test(arguments: ClipboardMonitor.resumeNotifications)
    func wakeNotificationResumesPollingAndFlushesPendingChange(name: Notification.Name) async {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        monitor.start()
        defer { monitor.stop() }

        self.post(NSWorkspace.screensDidSleepNotification)
        self.write("copied while asleep")
        self.post(name)
        #expect(monitor.isPolling)

        var iterator = monitor.snapshots.makeAsyncIterator()
        #expect(await self.text(of: iterator.next()) == "copied while asleep")
        // Flushed on wake, so nothing is left for the next tick.
        #expect(monitor.capturePendingSnapshot() == nil)
    }

    @Test func overlappingSleepNotificationsStayPausedUntilOneWake() {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        monitor.start()
        defer { monitor.stop() }

        for name in ClipboardMonitor.pauseNotifications {
            self.post(name)
            #expect(!monitor.isPolling)
        }
        self.post(NSWorkspace.didWakeNotification)
        #expect(monitor.isPolling)
        // The paired wake notifications that follow are no-ops.
        self.post(NSWorkspace.screensDidWakeNotification)
        self.post(NSWorkspace.sessionDidBecomeActiveNotification)
        #expect(monitor.isPolling)
        self.write("after wake")
        #expect(monitor.pollTick())
    }

    @Test func stopDuringSleepIsNotUndoneByWake() {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        monitor.start()
        self.post(NSWorkspace.willSleepNotification)
        monitor.stop()

        self.write("copied after stop")
        self.post(NSWorkspace.didWakeNotification)
        #expect(!monitor.isPolling)
        #expect(!monitor.pollTick())
    }

    @Test func wakeBeforeStartDoesNothing() {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        self.post(NSWorkspace.didWakeNotification)
        #expect(!monitor.isPolling)
    }

    @Test func restartAfterStopObservesSleepAgain() {
        defer { self.board.releaseGlobally() }
        let monitor = self.makeMonitor()
        monitor.start()
        monitor.stop()
        monitor.start()
        defer { monitor.stop() }
        #expect(monitor.isPolling)

        self.post(NSWorkspace.screensDidSleepNotification)
        #expect(!monitor.isPolling)
        self.post(NSWorkspace.screensDidWakeNotification)
        #expect(monitor.isPolling)
    }
}
