import Foundation
@testable import OverboardMac
import Testing

@MainActor
struct LoginItemServiceTests {
    private let home = URL(fileURLWithPath: "/Users/nicky", isDirectory: true)

    @Test func releaseInSystemApplicationsIsEligible() {
        let url = URL(fileURLWithPath: "/Applications/Overboard.app", isDirectory: true)
        #expect(LoginItemService.ineligibilityReason(
            bundleURL: url, isDebugBuild: false, homeDirectory: self.home
        ) == nil)
    }

    @Test func releaseInUserApplicationsIsEligible() {
        let url = URL(fileURLWithPath: "/Users/nicky/Applications/Overboard.app", isDirectory: true)
        #expect(LoginItemService.ineligibilityReason(
            bundleURL: url, isDebugBuild: false, homeDirectory: self.home
        ) == nil)
    }

    @Test func debugBuildIsIneligibleEvenInApplications() {
        let url = URL(fileURLWithPath: "/Applications/Overboard.app", isDirectory: true)
        let reason = LoginItemService.ineligibilityReason(
            bundleURL: url, isDebugBuild: true, homeDirectory: self.home
        )
        #expect(reason != nil)
    }

    @Test(arguments: [
        "/Users/nicky/Library/Developer/Xcode/DerivedData/Overboard-abc/Build/Products/Release/Overboard.app",
        "/Users/nicky/Downloads/Overboard.app",
        "/Volumes/Overboard/Overboard.app",
        "/private/var/folders/00/abc/T/AppTranslocation/123/d/Overboard.app",
        "/ApplicationsExtra/Overboard.app",
        "/Applications/Overboard.xctest",
    ])
    func releaseOutsideApplicationsIsIneligible(path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let reason = LoginItemService.ineligibilityReason(
            bundleURL: url, isDebugBuild: false, homeDirectory: self.home
        )
        #expect(reason != nil)
    }

    @Test func ineligibleServiceRefusesRegisterButAllowsUnregister() {
        var enabled = false
        var registerCalls = 0
        var unregisterCalls = 0
        let service = LoginItemService(
            ineligibilityReason: "Debug builds can’t register as a login item.",
            readEnabled: { enabled },
            performRegister: {
                registerCalls += 1
                enabled = true
            },
            performUnregister: {
                unregisterCalls += 1
                enabled = false
            }
        )

        #expect(!service.canRegister)
        #expect(service.setEnabled(true) == false)
        #expect(registerCalls == 0)

        // If an older build was already registered, turning it off still works.
        enabled = true
        #expect(service.setEnabled(false) == false)
        #expect(unregisterCalls == 1)
    }

    @Test func eligibleServiceRegistersAndResyncsOnFailure() {
        enum FakeError: Error { case denied }
        var enabled = false
        var shouldFail = false
        let service = LoginItemService(
            ineligibilityReason: nil,
            readEnabled: { enabled },
            performRegister: {
                if shouldFail {
                    throw FakeError.denied
                }
                enabled = true
            },
            performUnregister: {
                if shouldFail {
                    throw FakeError.denied
                }
                enabled = false
            }
        )

        #expect(service.canRegister)
        #expect(service.setEnabled(true) == true)
        #expect(service.isEnabled == true)

        shouldFail = true
        #expect(service.setEnabled(false) == true)

        shouldFail = false
        #expect(service.setEnabled(false) == false)
    }
}
