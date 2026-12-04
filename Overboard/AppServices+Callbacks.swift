import AppKit
import OverboardCore
import OverboardMac
import OverboardUI

/// Wiring for the overlay drawer, the launcher panel, and the emoji picker —
/// each panel's callbacks assigned to the shared services above. Split by
/// theme (`installLauncherCallbacks()`'s groups especially) so no single
/// function accumulates the branching of two dozen independent closures.
extension AppServices {
    func installOverlayCallbacks() {
        self.overlay.onRunClipQuicklink = { [weak self] item, quicklink in
            self?.invokeQuicklink(quicklink, with: item)
        }
        self.overlay.onCommit = { [weak self] item, mode, target in
            self?.pasteItem(item, mode: mode, into: target)
        }

        self.overlay.onCommitSnippet = { [weak self] snippet, target in
            self?.invokeSnippet(snippet, into: target, copyOnly: false)
        }
        self.overlay.onCopyClip = { [weak self] item in
            self?.copyClip(item)
        }
        self.overlay.onCopySnippet = { [weak self] snippet in
            self?.invokeSnippet(snippet, into: nil, copyOnly: true)
        }
        self.overlay.beforeInitialRefresh = { [weak self] in
            await self?.flushAndIngestPendingCapture()
        }

        self.overlay.onCommitTransform = { [weak self] item, transform, target in
            guard let self else { return }
            Task {
                guard let text = try? await self.store.plainText(for: item.id) else { return }
                await self.pasteDerivedText(transform.apply(to: text), from: item, into: target)
            }
        }

        self.overlay.onCommitEditedText = { [weak self] text, target in
            self?.pasteString(text, into: target)
        }

        self.overlay.onRunAction = { [weak self] action, items, target in
            guard let self else { return }
            Task {
                await self.runAction(action, on: items, target: target)
            }
        }

        self.overlay.onCommitAITransform = { [weak self] item, transform, target in
            guard let self else { return }
            Task {
                guard let text = try? await self.store.plainText(for: item.id) else { return }
                HUDController.shared.flash("✨ \(transform.label)…", duration: .seconds(15))
                do {
                    let result = try await AITransformer.apply(transform, to: text)
                    await self.pasteDerivedText(result, from: item, into: target)
                } catch {
                    HUDController.shared.flash((error as? AIFailure)?.userMessage ?? AIFailure.other.userMessage)
                    self.logger.error("AI transform failed")
                }
            }
        }
    }

    /// Pastes text derived from a clip (a transform or AI result) and counts
    /// it as a use of that clip once it reached the clipboard.
    private func pasteDerivedText(_ text: String, from item: ClipItem, into target: NSRunningApplication?) async {
        let outcome = await self.actions.pasteStringAndWait(text, into: target)
        if outcome == .copied || outcome == .dispatched {
            try? await self.store.markUsed(id: item.id)
        }
    }

    /// ⌘⇧↩ or the ⌘K "Add to Stack" entry on a launcher clip row. Reports the
    /// stack's size in the same words as the drawer's Add All to Stack action.
    private func addClipToStack(_ item: ClipItem) {
        self.stack.push(item)
        let count = self.stack.count
        HUDController.shared.flash("\(count) \(count == 1 ? "item" : "items") on the stack — ⌥⌘V to paste")
    }

    func installLauncherCallbacks() {
        self.installLauncherLifecycleCallbacks()
        self.installLauncherFileCallbacks()
        self.installLauncherClipCallbacks()
        self.installLauncherCommandCallbacks()
        self.installLauncherMiscCallbacks()
        self.installLauncherShellCallbacks()
        self.installLauncherSystemCallbacks()
        self.installLauncherCalendarCallbacks()
    }

    /// Summon-time refresh (pending capture, Spotify snapshot, running-app
    /// dots) and the search-invalidation hooks that keep the launcher's rows
    /// fresh while it's open.
    private func installLauncherLifecycleCallbacks() {
        if !Self.isDemo {
            FileIndexService.shared.onChange = { [weak self] in
                guard let self, self.launcher.isVisible else { return }
                self.launcherViewModel.scheduleSearch(preserveSelection: true)
            }
        }
        self.overlay.onBrowseHistoryState = { [weak self] state, target in
            self?.launcher.showBrowser(state: state, target: target)
        }
        self.launcher.onShowDrawer = { [weak self] state, target in
            self?.overlay.showBrowserState(state: state, target: target)
        }
        self.launcherViewModel.beforeInitialRefresh = { [weak self] in
            await self?.flushAndIngestPendingCapture()
        }
        // Reconcile the Spotify now-playing snapshot (its onChange only
        // refreshes an open panel, so a missed track change is caught here)
        // and snapshot running apps for the row indicator dots. Observation
        // runs only while the panel is visible.
        self.launcher.onWillShow = { [weak self] in
            guard let self, self.isStarted else { return }
            if !Self.isDemo {
                self.reconcileEnabledSources()
                self.spotify.refreshSnapshot()
                self.calendar.refreshSnapshot()
            }
            self.launcherViewModel.runningAppPaths = self.runningApps.snapshot()
            self.runningApps.startObserving()
        }
        self.launcher.onWillHide = { [weak self] in
            self?.runningApps.stopObserving()
        }
        self.runningApps.onChange = { [weak self] in
            guard let self, self.isStarted, self.launcher.isVisible else { return }
            self.launcherViewModel.runningAppPaths = self.runningApps.snapshot()
        }
    }

    /// Copy/paste/open/reveal for launcher rows backed by a filesystem path.
    private func installLauncherFileCallbacks() {
        self.launcher.onCopyText = { [weak self] text in
            self?.copyString(text, hud: "Result copied — ⌘V to paste")
        }
        self.launcher.onPasteText = { [weak self] text, target in
            self?.pasteString(text, into: target)
        }
        self.launcher.onOpenFile = { [weak self] url in
            guard let self else { return }
            let query = self.launcherViewModel.query
            let id = self.launcherViewModel.selectedResult?.id
            Task {
                do {
                    let needsDownload = FileAvailability.status(at: url) == .cloud
                    if needsDownload {
                        HUDController.shared.flash("Downloading \(url.lastPathComponent)…", duration: .seconds(60))
                    }
                    try await FileOpening.open(url)
                    if needsDownload {
                        HUDController.shared.flash("Opened \(url.lastPathComponent)")
                    }
                    if let id {
                        self.launcherViewModel.recordSuccessfulSelection(id: id, query: query)
                    }
                } catch {
                    HUDController.shared.flash(
                        "Couldn’t open \(url.lastPathComponent). Check its location or internet " +
                            "connection and try again.",
                        duration: .seconds(6)
                    )
                }
            }
        }
        self.launcher.onRevealFile = { url in
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        self.launcher.onCopyPath = { [weak self] path in
            self?.copyString(path, hud: "Path copied")
        }
        self.launcher.onOpenWebSearch = { url in
            NSWorkspace.shared.open(url)
        }
        self.launcher.onOpenSystemSetting = { url in
            NSWorkspace.shared.open(url)
        }
    }

    /// Paste/copy for clips and snippets picked in the launcher.
    private func installLauncherClipCallbacks() {
        self.launcher.onRunClipQuicklink = { [weak self] item, quicklink in
            self?.invokeQuicklink(quicklink, with: item)
        }
        self.launcher.onPasteClip = { [weak self] item, mode, target in
            guard let self else { return }
            let query = self.launcherViewModel.query
            self.pasteItem(item, mode: mode, into: target) { [weak self] in
                self?.launcherViewModel.recordSuccessfulSelection(id: LauncherResult.clip(item).id, query: query)
            }
        }
        self.launcher.onCopyClip = { [weak self] item in
            self?.copyClip(item)
        }
        self.launcher.onAddClipToStack = { [weak self] item in
            self?.addClipToStack(item)
        }
        self.launcher.onPasteSnippet = { [weak self] snippet, target in
            self?.invokeSnippet(snippet, into: target, copyOnly: false)
        }
        self.launcher.onCopySnippet = { [weak self] snippet in
            self?.invokeSnippet(snippet, into: nil, copyOnly: true)
        }
    }

    /// The `:pause`/`:resume`/`:clear`/`:stats`/`:settings` command palette rows.
    private func installLauncherCommandCallbacks() {
        self.launcher.onRunCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .version, .settings: Self.openSettings()
            // `:stats` has no action of its own — ↩ opens Settings, where the
            // full library breakdown lives (the row subtitle is the summary).
            // Deep-links straight to the History tab via SettingsNavigation.
            case .stats: Self.openSettings(tab: .history)
            case .pause: self.setCapturePaused(true)
            case .resume: self.setCapturePaused(false)
            case .clear: self.confirmAndClearHistory()
            }
        }
    }

    /// Spotify row actions, Ask AI, and app quit/reveal — the launcher
    /// callbacks that don't fit the groups above.
    private func installLauncherMiscCallbacks() {
        self.launcher.onCopyNowPlayingLink = { [weak self] track in
            let text = track.shareURL?.absoluteString ?? "\(track.title) — \(track.artist)"
            self?.copyString(text, hud: "Spotify link copied — ⌘V to paste")
        }
        self.launcher.onOpenSpotify = { _ in
            let id = SpotifyNowPlayingMonitor.spotifyBundleID
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                app.activate()
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
        self.launcher.onAskAI = { [weak self] prompt, delivery, target in
            guard let self else { return }
            // Read the clipboard text now — the launcher captured `target`
            // before hiding, so a paste lands back in the originating app.
            guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                HUDController.shared.flash("Clipboard is empty")
                return
            }
            Task {
                HUDController.shared.flash("✨ Thinking…", duration: .seconds(15))
                do {
                    let result = try await AITransformer.apply(prompt: prompt, to: text)
                    switch delivery {
                    case .paste: self.pasteString(result, into: target)
                    case .copy: self.copyString(result, hud: "Copied — ⌘V to paste")
                    }
                } catch {
                    HUDController.shared.flash((error as? AIFailure)?.userMessage ?? AIFailure.other.userMessage)
                    self.logger.error("Ask AI failed")
                }
            }
        }
        self.launcher.onQuitApp = { url in
            // Match the running instance by its bundle URL and ask it to quit.
            NSWorkspace.shared.runningApplications
                .first { $0.bundleURL == url }?
                .terminate()
        }
        self.launcher.onOpenClipLink = { url in
            NSWorkspace.shared.open(url)
        }
    }

    /// The `>`-prefixed shell row: runs the command in Ghostty. Quicklinks
    /// need no callback of their own — they route through the existing
    /// `onOpenWebSearch(url)`.
    private func installLauncherShellCallbacks() {
        self.launcher.onRunShellCommand = { command in
            Task {
                do {
                    try await GhosttyLauncher.run(command)
                } catch {
                    HUDController.shared.flash("Couldn't open Ghostty")
                }
            }
        }
    }

    /// Lock/sleep/restart and audio-output switching. `SystemActionService`
    /// can't flash a HUD itself (OverboardMac sits below OverboardUI in the
    /// module graph), so its failures are routed here.
    private func installLauncherSystemCallbacks() {
        SystemActionService.shared.onFailure = { message in
            HUDController.shared.flash(message)
        }
        self.launcher.onRunSystemAction = { action in
            SystemActionService.shared.perform(action)
        }
        self.launcher.onSwitchAudioOutput = { device in
            do {
                try AudioOutputService.shared.setDefaultOutput(device)
                HUDController.shared.flash("Output → \(device.name)")
            } catch {
                HUDController.shared.flash("Couldn't switch output")
            }
        }
    }

    /// ↩/⌘↩/⌥↩ on a calendar-event row: join the meeting, copy its link, or
    /// open the event in Calendar.app.
    private func installLauncherCalendarCallbacks() {
        self.launcher.onJoinMeeting = { _, url in
            NSWorkspace.shared.open(url)
        }
        self.launcher.onCopyMeetingLink = { [weak self] _, url in
            self?.copyString(url.absoluteString, hud: "Meeting link copied — ⌘V to paste")
        }
        self.launcher.onOpenInCalendar = { event in
            CalendarSource.openInCalendar(event)
        }
    }

    func installEmojiCallbacks() {
        // Both paths reuse the shared clipboard plumbing: marker tagging keeps
        // the emoji out of history, and paste falls back to copy-only + HUD
        // without Accessibility.
        self.emojiPicker.onPaste = { [weak self] emoji, target in
            self?.pasteString(emoji, into: target)
        }
        self.emojiPicker.onCopy = { [weak self] emoji in
            self?.copyString(emoji, hud: "Copied — ⌘V to paste")
        }
    }
}
