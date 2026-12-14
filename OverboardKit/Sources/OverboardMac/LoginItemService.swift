import Foundation
import OverboardCore
import ServiceManagement

/// Wraps `SMAppService.mainApp` so only an installed Release build can register
/// itself as a macOS Login Item.
///
/// `SMAppService.mainApp.register()` pins the exact bundle URL of the running
/// binary in `backgroundtaskmanagementd`. Because Debug and Release share one
/// bundle identifier (`com.nickysemenza.overboard`, so Accessibility grants
/// survive rebuilds), toggling Launch at login from an Xcode DerivedData build
/// pins that stale build forever — even after Homebrew updates
/// `/Applications/Overboard.app`. Unregistering stays allowed so an already-
/// registered build can still clean up after itself.
public final class LoginItemService {
    public static let shared = LoginItemService()

    /// Why this running bundle cannot register as a login item, or `nil` when
    /// registration is allowed.
    public let ineligibilityReason: String?

    private let readEnabled: () -> Bool
    private let performRegister: () throws -> Void
    private let performUnregister: () throws -> Void

    public var canRegister: Bool {
        self.ineligibilityReason == nil
    }

    public var isEnabled: Bool {
        self.readEnabled()
    }

    public convenience init(
        bundleURL: URL = Bundle.main.bundleURL,
        isDebugBuild: Bool = AppVersion.isDebugBuild,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.init(
            ineligibilityReason: Self.ineligibilityReason(
                bundleURL: bundleURL,
                isDebugBuild: isDebugBuild,
                homeDirectory: homeDirectory
            ),
            readEnabled: { SMAppService.mainApp.status == .enabled },
            performRegister: { try SMAppService.mainApp.register() },
            performUnregister: { try SMAppService.mainApp.unregister() }
        )
    }

    /// Static stub for SwiftUI previews and snapshot tests so they never query
    /// or mutate the host Mac's Login Items database.
    public convenience init(isEnabled: Bool, ineligibilityReason: String? = nil) {
        self.init(
            ineligibilityReason: ineligibilityReason,
            readEnabled: { isEnabled },
            performRegister: {},
            performUnregister: {}
        )
    }

    init(
        ineligibilityReason: String?,
        readEnabled: @escaping () -> Bool,
        performRegister: @escaping () throws -> Void,
        performUnregister: @escaping () throws -> Void
    ) {
        self.ineligibilityReason = ineligibilityReason
        self.readEnabled = readEnabled
        self.performRegister = performRegister
        self.performUnregister = performUnregister
    }

    /// Applies the requested login-item state and returns the resulting status.
    /// Enabling from an ineligible build is a no-op and never calls
    /// `SMAppService.mainApp.register()`.
    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            guard self.canRegister else { return self.readEnabled() }
            try? self.performRegister()
        } else {
            try? self.performUnregister()
        }
        return self.readEnabled()
    }

    /// Pure eligibility check: only a Release `.app` bundle installed in
    /// `/Applications` or `~/Applications` may register as a login item.
    public nonisolated static func ineligibilityReason(
        bundleURL: URL,
        isDebugBuild: Bool,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        if isDebugBuild {
            return "Debug builds can’t register as a login item."
        }
        let bundlePath = bundleURL.standardizedFileURL.path
        let userApplications = homeDirectory.standardizedFileURL
            .appendingPathComponent("Applications", isDirectory: true).path
        let inApplications = bundlePath.hasPrefix("/Applications/") || bundlePath.hasPrefix(userApplications + "/")
        guard bundleURL.pathExtension.lowercased() == "app", inApplications else {
            return "Move Overboard to Applications to launch at login."
        }
        return nil
    }
}
