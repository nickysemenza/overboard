import Foundation
@testable import OverboardMac
import Testing

/// The `didBecomeActiveNotification` path refreshes only while a standard
/// window is on screen, and never twice within `activationRefreshInterval`.
/// Explicit `refresh()` calls always run and also restart that interval.
/// Stubbed instances make no system calls, so these exercise the gate alone.
@MainActor
struct PermissionServiceActivationTests {
    private let start = ContinuousClock.now
    private let interval = PermissionService.activationRefreshInterval

    @Test func activationWithoutAVisibleWindowNeverRefreshes() {
        let service = PermissionService(accessibility: .granted)
        #expect(!service.refreshForActivation(at: self.start, hasVisibleWindow: false))
        #expect(!service.refreshForActivation(at: self.start + .seconds(600), hasVisibleWindow: false))
    }

    @Test func skippedActivationDoesNotStartTheInterval() {
        let service = PermissionService(accessibility: .granted)
        #expect(!service.refreshForActivation(at: self.start, hasVisibleWindow: false))
        #expect(service.refreshForActivation(at: self.start + .milliseconds(100), hasVisibleWindow: true))
    }

    @Test func rapidActivationsCollapseIntoOneRefresh() {
        let service = PermissionService(accessibility: .granted)
        #expect(service.refreshForActivation(at: self.start, hasVisibleWindow: true))
        #expect(!service.refreshForActivation(at: self.start + .milliseconds(500), hasVisibleWindow: true))
        #expect(!service.refreshForActivation(
            at: self.start + self.interval - .milliseconds(1),
            hasVisibleWindow: true
        ))
        #expect(service.refreshForActivation(at: self.start + self.interval, hasVisibleWindow: true))
    }

    @Test func explicitRefreshSuppressesTheActivationRightAfterIt() {
        // Opening Settings fires both `.onAppear { refresh() }` and an app
        // activation; only one read should happen.
        let service = PermissionService(accessibility: .granted)
        service.refresh()
        let afterAppear = ContinuousClock.now
        #expect(!service.refreshForActivation(at: afterAppear, hasVisibleWindow: true))
        #expect(service.refreshForActivation(at: afterAppear + self.interval, hasVisibleWindow: true))
    }

    @Test func intervalIsTwoSeconds() {
        #expect(self.interval == .seconds(2))
    }
}
