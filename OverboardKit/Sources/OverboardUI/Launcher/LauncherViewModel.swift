import Foundation
import Observation
import os
import OverboardCore
import OverboardMac

/// State machine for the launcher bar: instant calculator/web rows on every
/// keystroke, indexed file rows merged by relevance as they arrive.
///
/// The implementation is split across extensions in this directory:
/// `LauncherViewModel+Search.swift` (the keystroke-to-results pipeline),
/// `LauncherViewModel+History.swift` (search history and ⌘⌫),
/// `LauncherViewModel+Commit.swift` (row actions, Return chords and
/// `perform`/`commit`), and `LauncherViewModel+Palette.swift` (the ⌘K action
/// palette). Several stored properties below are `internal` rather than
/// `private` purely so those extensions — in other files — can read/write
/// them; none of that widening reaches past this module's public API.
@Observable
public final class LauncherViewModel {
    /// A Return chord. ↩, ⌘↩ and ⌥↩ run the selected row's actions 0, 1 and 2
    /// (the `LauncherActions.hint(at:)` order); ⇧↩ pastes as plain text and
    /// ⌘⇧↩ adds a clip to the paste stack. `commitTarget(for:)` is the map.
    public enum CommitModifier: Sendable {
        case none, command, option, shift, commandShift
    }

    /// How an "Ask AI" row delivers its result: ↩ pastes into the target app,
    /// ⌘↩ copies to the clipboard.
    public enum AskAIDelivery: Sendable {
        case paste, copy
    }

    public var query = ""
    public internal(set) var results: [LauncherResult] = []
    public var selectedIndex = 0
    public var scope: LauncherScope = .all
    public var clipboardFilter = ClipboardFilter()
    public internal(set) var sources: [String] = []
    public internal(set) var hasMoreClipboard = false
    var clipboardLimit = 200
    public var targetAppName = "previous app"
    public var isPreviewVisible = false
    public var statusMessage: String?
    public internal(set) var isSearching = false
    var userSelected = false
    let clipboardStore: ClipStore?
    private var observationTask: Task<Void, Never>?

    public var selectedResult: LauncherResult? {
        self.results.indices.contains(self.selectedIndex) ? self.results[self.selectedIndex] : nil
    }

    public var showsPreview: Bool {
        self.isPreviewVisible
    }

    public var primaryActionLabel: String? {
        guard let action = self.primaryAction else { return nil }
        if action == .paste {
            return "Paste to \(self.targetAppName)"
        }
        if action == .search {
            return "Search Google"
        }
        return action.label
    }

    public func setScope(_ scope: LauncherScope) {
        guard self.scope != scope else { return }
        self.scope = scope
        self.isPreviewVisible = false
        self.closePalette()
        self.scheduleSearch()
        self.onLayoutChanged()
    }

    /// Tab / ⇧Tab: steps `LauncherScope.allCases` by `delta` (usually ±1),
    /// wrapping past either end, so repeated presses cycle the scope bar
    /// indefinitely instead of stopping at "All" or "Apps".
    public func cycleScope(_ delta: Int) {
        let cases = LauncherScope.allCases
        guard let index = cases.firstIndex(of: self.scope) else { return }
        let count = cases.count
        let next = ((index + delta) % count + count) % count
        self.setScope(cases[next])
    }

    public func togglePreview() {
        guard self.selectedResult != nil else { return }
        self.userSelected = true
        self.isPreviewVisible.toggle()
        self.onLayoutChanged()
    }

    public func loadMoreClipboard() {
        self.clipboardLimit += 200
        self.scheduleSearch(preserveSelection: true)
    }

    public func select(at index: Int) {
        guard self.results.indices.contains(index) else { return }
        // A Return queued for the automatic pick no longer applies.
        self.pendingCommit = nil
        self.userSelected = true
        self.selectedIndex = index
    }

    public func startObserving() {
        self.searchIsActive = true
        guard let clipboardStore else { return }
        self.observationTask?.cancel()
        self.observationTask = Task { [weak self] in
            do {
                // The first value arrives as observation starts, so this also
                // loads the source list once per summon.
                for try await _ in clipboardStore.observeRecent() {
                    guard !Task.isCancelled, let self else { return }
                    self.scheduleSearch(preserveSelection: true)
                    self.refreshSources()
                }
            } catch {
                self?.statusMessage = "Clipboard updates paused. Reopen to try again."
            }
        }
    }

    public func stopObserving() {
        self.searchIsActive = false
        self.pendingCommit = nil
        self.initialRefreshTask = nil
        self.searchGeneration += 1
        self.observationTask?.cancel()
        self.observationTask = nil
        self.searchTask?.cancel()
        self.secondaryTask?.cancel()
        self.secondaryTask = nil
        // A cancelled task never reaches `finishSearch`, so release anything
        // parked in `settle()` and don't leave the spinner flag stuck on a
        // hidden panel; `prepareForShow` re-arms it on the next summon.
        self.finishSearch(self.searchGeneration)
    }

    public func moveSelection(_ delta: Int) {
        guard !self.results.isEmpty else { return }
        self.select(at: min(max(self.selectedIndex + delta, 0), self.results.count - 1))
    }

    /// Bumped on every summon so the view re-asserts text-field focus
    /// (onAppear only fires once — the hosting view is reused).
    public internal(set) var showGeneration = 0

    /// Recent searches, most-recent last; persisted across launches. Surfaced as
    /// the result rows when the field is empty.
    public internal(set) var history: [String] = Defaults[.launcherSearchHistory]
    static let maxHistory = 20
    /// How many recents to actually show on an empty field — a short hint, not a
    /// full history dump that fills the panel.
    let maxRecentRows = 3

    // Effects, executed by the app layer.
    public var onCopyText: (String) -> Void = { _ in }
    public var onPasteText: (String) -> Void = { _ in }
    public var onOpenFile: (URL) -> Void = { _ in }
    public var onRevealFile: (URL) -> Void = { _ in }
    public var onCopyPath: (String) -> Void = { _ in }
    public var onOpenWebSearch: (URL) -> Void = { _ in }
    public var onOpenSystemSetting: (URL) -> Void = { _ in }
    public var onPasteClip: (ClipItem, PasteMode) -> Void = { _, _ in }
    public var onCopyClip: (ClipItem) -> Void = { _ in }
    public var onPasteSnippet: (Snippet) -> Void = { _ in }
    public var onCopySnippet: (Snippet) -> Void = { _ in }
    public var onRunCommand: (LauncherCommand) -> Void = { _ in }
    public var onCopyNowPlayingLink: (NowPlayingTrack) -> Void = { _ in }
    public var onOpenSpotify: (NowPlayingTrack) -> Void = { _ in }
    /// Run a free-text Apple Intelligence prompt over the clipboard text and
    /// deliver the result (↩ paste / ⌘↩ copy).
    public var onAskAI: (String, AskAIDelivery) -> Void = { _, _ in }
    /// Terminate a running app (⌘K → Quit on a running app row); the URL is the
    /// app bundle's file URL.
    public var onQuitApp: (URL) -> Void = { _ in }
    /// Open a link clip's URL in the browser (⌘K → Open Link on a link clip).
    public var onOpenClipLink: (URL) -> Void = { _ in }
    /// Run a system action (lock/sleep/restart) row's ↩.
    public var onRunSystemAction: (SystemAction) -> Void = { _ in }
    /// Switch the system default output to this device (⌘K/↩ on an audio
    /// output row).
    public var onSwitchAudioOutput: (AudioOutputDevice) -> Void = { _ in }
    /// Run a ">"-prefixed shell command's ↩ (opens Ghostty).
    public var onRunShellCommand: (String) -> Void = { _ in }
    /// ↩ on a calendar event with a detected join link.
    public var onJoinMeeting: (CalendarEvent, URL) -> Void = { _, _ in }
    /// ⌘↩ on a calendar event with a detected join link.
    public var onCopyMeetingLink: (CalendarEvent, URL) -> Void = { _, _ in }
    /// ⌥↩ (or ↩, when there's no join link) on a calendar event.
    public var onOpenInCalendar: (CalendarEvent) -> Void = { _ in }
    /// Only explicit scope/preview changes resize the window; result updates
    /// stay inside the existing scrolling viewport.
    public var onLayoutChanged: () -> Void = {}

    /// Bundle paths of apps macOS currently reports as running. `AppServices`
    /// snapshots `NSWorkspace.runningApplications` into this on summon and on
    /// change while the panel is visible, which drives `isSelectedAppRunning`
    /// and the "Switch to" / Quit actions. Empty in tests and previews that
    /// don't wire that snapshot up.
    public var runningAppPaths: Set<String> = []

    /// Ambient rows pinned under the empty All view (the up-next calendar
    /// event, the Spotify now-playing row), after the recents. Evaluated on
    /// each `setResults` pass; a non-empty query leaves them out, so a search
    /// lists only what it matched.
    public var pinnedResults: () -> [LauncherResult] = { [] }

    /// Awaited before the first clipboard read of each summon, so a capture
    /// still pending in the clipboard monitor makes the first list. Wired by
    /// the app layer; nil in tests and previews.
    public var beforeInitialRefresh: (() async -> Void)?
    /// This summon's `beforeInitialRefresh` run, started by `prepareForShow`
    /// and awaited by every clipboard-reading pass until the panel hides.
    var initialRefreshTask: Task<Void, Never>?
    var sourcesTask: Task<Void, Never>?

    let instantRouter: QueryRouter
    let secondaryProviders: [any LauncherProvider]
    var searchTask: Task<Void, Never>?
    /// Bumped by every `scheduleSearch` call; lets a cancelled task's deferred
    /// cleanup recognize it's stale instead of clobbering a newer task's state.
    var searchGeneration = 0
    var searchIsActive = true
    var activeSearchContext = LauncherSearchContext()
    /// True between a keystroke and the first `setResults` for that query.
    /// The previous list stays on screen for continuity, but it belongs to an
    /// older query, so `perform` must not act on it; ↩ pressed in that window
    /// waits in `pendingCommit` for the new results instead.
    var resultsAreStale = false
    /// A Return chord pressed before its query settled, run by `finishSearch`
    /// once it does. See `commit(modifier:onAddClipToStack:)`.
    var pendingCommit: PendingCommit?

    /// The instant pass's rows, cached so the debounced secondary pass can
    /// splice its own results in without redoing the (cheap but not free)
    /// instant router call.
    var lastInstantResults: [LauncherResult] = []

    /// A generation-owned debounce and provider task, cancelled on query changes
    /// and hide so a slow predecessor cannot block the latest search.
    var secondaryTask: Task<Void, Never>?
    let secondaryDebounceInterval: Duration

    /// FTS match excerpts for the clip rows currently on screen, keyed by
    /// item id. Computed once per search pass (batched into a single store
    /// call) instead of per row, so typing doesn't fire dozens of concurrent
    /// SQLite calls — one per visible clip row, every keystroke.
    public internal(set) var matchExcerpts: [String: String] = [:]

    /// Makes the keystroke-to-results pipeline visible in Instruments: the
    /// instant pass (apps/calc/web, every keystroke) and the debounced
    /// secondary pass (indexed files/clipboard FTS/snippet scans) each get their
    /// own interval. `SearchPerformanceTests` documents the ~30ms
    /// keystroke-to-results budget these intervals make visible. Signposts
    /// cost effectively nothing when no tracing session is attached.
    let searchSignposter = OSSignposter(subsystem: "com.nickysemenza.overboard", category: "Search")

    /// Parked `settle()` callers, resumed by `finishSearch`. A list rather than
    /// a single continuation because several waiters can be outstanding.
    var settleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Instant providers (apps) answer from memory and render on every
    /// keystroke alongside the calculator; secondary providers (files) run
    /// concurrently and merge without displacing a manual selection.
    public init(
        instantProviders: [any LauncherProvider] = [],
        secondaryProviders: [any LauncherProvider],
        commandProvider: CommandProvider = CommandProvider(),
        clipboardStore: ClipStore? = nil,
        // The "Ask AI" fallback row (after the web row). Default dark so
        // tests/previews don't light it up; AppServices injects the real gate.
        askAIProvider: AskAIProvider = AskAIProvider(isAvailable: { false }),
        // Zero in tests that need the secondary pass to land immediately.
        secondaryDebounceInterval: Duration = .milliseconds(20),
        defaultClipboard: Bool = false
    ) {
        self.clipboardStore = clipboardStore
        self.scope = defaultClipboard ? .clipboard : .all
        self.history = Self.normalizedHistory(Defaults[.launcherSearchHistory])
        self.instantRouter = QueryRouter(
            providers: [commandProvider, CalculatorProvider()] + instantProviders
                + [WebSearchProvider(), askAIProvider]
        )
        self.secondaryProviders = secondaryProviders
        self.secondaryDebounceInterval = secondaryDebounceInterval
    }

    // MARK: - ⌘K action palette

    //
    // (Stored properties only — the palette's behavior lives in
    // `LauncherViewModel+Palette.swift`; these have to stay here because
    // extensions can't declare stored properties.)

    public internal(set) var isPaletteOpen = false
    public var paletteQuery: String = ""
    public var paletteIndex: Int = 0
}
