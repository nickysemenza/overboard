import OverboardMac
@testable import OverboardUI
import SnapshotTesting
import SwiftUI
import Testing

/// The first-run window, in both appearances. Accessibility is stubbed as
/// denied because that's the state a real first launch is in — the Grant
/// buttons have to fit.
@MainActor
struct WelcomeSnapshotTests {
    private func host() -> NSImage {
        snapshotImage(
            WelcomeView(
                permissions: PermissionService(accessibility: .denied),
                loginItem: LoginItemService(isEnabled: false),
                openShortcutSettings: {},
                onDone: {}
            ),
            width: 460,
            height: 400
        )
    }

    @Test func welcome() {
        assertSnapshot(of: self.host(), as: snapshotImageStrategy, record: snapshotRecordingMode)
    }
}
