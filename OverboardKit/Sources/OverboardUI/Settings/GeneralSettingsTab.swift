import AppKit
import Defaults
import KeyboardShortcuts
import OverboardCore
import OverboardMac
import SwiftUI

struct GeneralSettingsTab: View {
    @Default(.restoreClipboard) private var restoreClipboard
    @Default(.launcherFileResults) private var launcherFileResults
    @Default(.launcherClipResults) private var launcherClipResults
    @Default(.launcherSnippetResults) private var launcherSnippetResults
    @Default(.launcherSettingsResults) private var launcherSettingsResults
    @Default(.launcherNowPlaying) private var launcherNowPlaying
    @Default(.launcherCalendarEvents) private var launcherCalendarEvents
    @Default(.launcherAppAliases) private var launcherAppAliases
    @Default(.launcherQuicklinks) private var launcherQuicklinks

    /// Second half of the "Source" row's tooltip — split out so the ternary
    /// doesn't nest quoted strings inside a string interpolation.
    private static var gitSourceHelpSuffix: String {
        AppVersion.isDirtyOrAhead
            ? "ahead of, or dirty against, that tag."
            : "matching the tag means it’s a clean release build."
    }

    var body: some View {
        Form {
            Section {
                KeyboardShortcuts.Recorder("Show Drawer", name: .toggleDrawer)
                KeyboardShortcuts.Recorder("Paste next from stack", name: .pasteNextFromStack)
                KeyboardShortcuts.Recorder("Show Launcher", name: .toggleLauncher)
                KeyboardShortcuts.Recorder("Show Emoji Picker", name: .toggleEmojiPicker)
            } header: {
                Text("Shortcuts")
            } footer: {
                Text(
                    """
                    The emoji picker's default shortcut (⌃⌘Space) takes over the system emoji \
                    viewer's binding while Overboard is running — record a different one here to \
                    get the system viewer back.
                    """
                )
            }

            Section {
                Toggle("Show snippet results in launcher", isOn: self.$launcherSnippetResults)
                Toggle("Show clipboard history in launcher", isOn: self.$launcherClipResults)
                Toggle("Show file results in launcher", isOn: self.$launcherFileResults)
                Toggle(
                    "Show system settings, actions, and audio outputs in launcher",
                    isOn: self.$launcherSettingsResults
                )
                Toggle("Show Spotify now playing in launcher", isOn: self.$launcherNowPlaying)
                Toggle("Show calendar events in launcher", isOn: self.$launcherCalendarEvents)
            } header: {
                Text("Launcher")
            } footer: {
                Text(
                    """
                    All mixes apps, files, clipboard, snippets, calculator, system settings, AI, \
                    now playing, and calendar events. System settings, actions, and audio outputs \
                    also add Lock Screen, Sleep, Restart, and switching your Mac’s audio output \
                    device. Use ⌘1–4 to switch scopes. File search locations are managed in Files.
                    """
                )
            }

            Section {
                Text("App aliases").font(.headline)
                LauncherConfigurationEditor(appliedText: self.$launcherAppAliases, kind: .aliases)
                Text("Quicklinks").font(.headline)
                LauncherConfigurationEditor(appliedText: self.$launcherQuicklinks, kind: .quicklinks)
            } header: {
                Text("Aliases and quicklinks")
            } footer: {
                Text(
                    """
                    Aliases are one “sm = Sublime Merge” per line; initials work automatically. \
                    Quicklinks are one “gh = https://github.com/search?q={query}” per line \
                    (optionally “gh = GitHub | URL”) — type the keyword, a space, then your search.
                    """
                )
            }

            Section {
                LaunchAtLoginToggle()
                Toggle("Restore previous clipboard after paste", isOn: self.$restoreClipboard)
            } header: {
                Text("Clipboard")
            }

            Section {
                Text("Link previews use stored metadata and local assets only.")
            } header: {
                Text("Link previews")
            } footer: {
                Text(
                    """
                    Overboard does not contact copied URLs in the background. Opening a link, \
                    web search, or quicklink is an explicit action you control.
                    """
                )
            }

            Section {
                LabeledContent("Version", value: AppVersion.marketing)
                    .help("The tagged release this build descends from; it only changes when a release is cut.")
                LabeledContent(
                    "Build",
                    value: AppVersion.isDebugBuild ? "\(AppVersion.build) (Debug)" : AppVersion.build
                )
                if let git = AppVersion.gitDescribe {
                    LabeledContent("Source") {
                        HStack(spacing: 6) {
                            if AppVersion.isDirtyOrAhead {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                            }
                            Text(git).font(.body.monospaced())
                        }
                    }
                    .help("The exact git state this build was built from — \(Self.gitSourceHelpSuffix)")
                }
                Button("Copy Version Info") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(AppVersion.summary, forType: .string)
                }
            } header: {
                Text("About")
            }
        }
        .formStyle(.grouped)
    }
}

/// The login-item toggle, shared by Settings → General and the Welcome window
/// so the register/unregister handling (and its failure re-sync) lives once.
struct LaunchAtLoginToggle: View {
    private let loginItem: LoginItemService
    @State private var launchAtLogin: Bool

    init(loginItem: LoginItemService = .shared) {
        self.loginItem = loginItem
        self._launchAtLogin = State(initialValue: loginItem.isEnabled)
    }

    /// An ineligible build (Debug or running outside Applications) cannot
    /// register itself, though turning an already-registered entry off stays
    /// enabled so the user can clean it up.
    private var canToggle: Bool {
        self.loginItem.canRegister || self.launchAtLogin
    }

    var body: some View {
        Toggle(isOn: self.$launchAtLogin) {
            Text("Launch at login")
            if let reason = self.loginItem.ineligibilityReason {
                Text(reason)
            }
        }
        .disabled(!self.canToggle)
        .help(self.loginItem.ineligibilityReason ?? "")
        .onChange(of: self.launchAtLogin) {
            let applied = self.loginItem.setEnabled(self.launchAtLogin)
            if applied != self.launchAtLogin {
                self.launchAtLogin = applied
            }
        }
    }
}

#if DEBUG
    #Preview("General") {
        GeneralSettingsTab()
            .frame(width: 520, height: 580)
    }
#endif
