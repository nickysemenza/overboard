import AsyncAlgorithms
import Foundation
import Observation
import os
import OverboardCore

public enum DrawerMode: Sendable {
    case history
    case snippets
}

public enum PreviewState: Sendable {
    case hidden
    case viewing
    case editing
}

@Observable
public final class DrawerViewModel {
    /// `internal(set)`: mutated from `deleteSelected()` in the actions
    /// extension in another file, in addition to `refresh` in this file.
    public internal(set) var items: [ClipItem] = []
    /// The last unfiltered recent list, which every summon opens on.
    /// `internal`: pruned from `deleteSelected()` too.
    var recentItems: [ClipItem] = []
    public private(set) var snippets: [Snippet] = []
    public private(set) var mode: DrawerMode = .history
    public var query: String = ""
    public private(set) var browserFilter = ClipboardFilter()
    private var pendingBrowserState: ClipboardBrowserHandoff?
    /// The frontmost app's name when the drawer was summoned — the footer's
    /// "Paste to …" label and paste destination. Set by `OverlayController`,
    /// the same way `LauncherPanelController.show(…)` sets the launcher's.
    public var targetAppName: String = .init(localized: "previous app", bundle: .module)
    public var selectedIndex: Int = 0
    /// Extra selected indices beyond the anchor (⇧arrows / ⌘-click). Empty
    /// means plain single selection. `internal(set)`: mutated from the
    /// multi-selection and paste-action extensions in other files.
    public internal(set) var multiSelection: Set<Int> = []
    /// True from the moment the query, filter, mode, or summon changes until
    /// a refresh for them lands: the cards on screen still belong to the
    /// previous query. A commit made in that window, such as Return pressed
    /// straight after typing, waits in `pendingAction` instead of acting on
    /// the old selection.
    public private(set) var resultsAreStale = false
    /// The commit made while `resultsAreStale`; it runs against the fresh
    /// selection as soon as the matching cards land. Moving the selection,
    /// typing on, toggling the mode, preview, or palette, a new summon, or
    /// hiding the drawer drops it. `internal`: set and cleared from the
    /// action, selection, preview, and palette extensions.
    var pendingAction: PanelActionID?
    /// Awaited on every summon just before the first fetch, so work that adds
    /// to history (a capture still pending on the pasteboard) shows up as the
    /// first card instead of a refresh later.
    public var beforeInitialRefresh: (() async -> Void)?

    let logger = Logger(subsystem: "com.nickysemenza.overboard", category: "drawer")

    public let stack: PasteStack

    /// Called when the user commits an item (Return, click, ⌘n).
    public var onCommit: (ClipItem, PasteMode) -> Void = { _, _ in }
    public var onCommitSnippet: (Snippet) -> Void = { _ in }
    public var onCopyClip: (ClipItem) -> Void = { _ in }
    public var onRunClipQuicklink: ((ClipItem, Quicklink) -> Void)?
    public var onCopySnippet: (Snippet) -> Void = { _ in }
    public var onCommitTransform: (ClipItem, ClipTransform) -> Void = { _, _ in }
    public var onCommitAITransform: (ClipItem, AITransform) -> Void = { _, _ in }
    public var onDismiss: () -> Void = {}
    public var onBrowseHistory: () -> Void = {}
    /// Set by DrawerView, which owns the SwiftUI openSettings environment action.
    public var onOpenSettings: () -> Void = {}
    /// Runs a clip action against the selected items.
    public var onRunAction: (ClipAction, [ClipItem]) -> Void = { _, _ in }

    // MARK: - ⌘K palette state (behavior in DrawerViewModel+Palette.swift)

    /// `internal(set)`: mutated from the palette extension in another file.
    public internal(set) var isPaletteOpen = false
    public var paletteQuery: String = ""
    public var paletteIndex: Int = 0

    // MARK: - Preview / edit state (behavior in DrawerViewModel+Preview.swift)

    /// `internal(set)`: mutated from the preview/edit extension in another file.
    public internal(set) var previewState: PreviewState = .hidden
    public var editText: String = ""
    /// Pastes user-edited text instead of the original item.
    public var onCommitEditedText: (String) -> Void = { _ in }
    /// The controller resizes the panel when the preview pane opens/closes.
    public var onPreviewVisibilityChanged: (Bool) -> Void = { _ in }
    /// Height of the drawer's glass shell in the collapsed state, reported by
    /// `DrawerView` from its own layout so the controller can size the panel
    /// to what the content actually needs (the saved-search chip bar comes
    /// and goes). `nil` until the drawer has laid out once.
    public internal(set) var collapsedShellHeight: CGFloat?
    /// False while the panel is built but offscreen (prewarmed at launch, or
    /// hidden after a summon). Cards skip syntax highlighting then, so
    /// prewarming never boots Highlightr's ~50 MB JavaScript engine for cards
    /// nobody sees; they highlight when the drawer is shown. Defaults to true
    /// so previews and snapshot tests render exactly as before.
    public internal(set) var isPanelVisible = true

    let store: ClipStore
    /// `internal`: cancelled and restarted from `jump(toItemID:)` in the
    /// multi-selection extension, in addition to this file.
    var searchTask: Task<Void, Never>?
    private var liveUpdateTask: Task<Void, Never>?
    /// Keystrokes funnel through here; one long-lived consumer debounces them.
    private let searchChannel = AsyncChannel<Void>()
    private var searchDebounceTask: Task<Void, Never>?

    /// Card views need read access for thumbnails and drag payloads.
    var storeForCards: ClipStore {
        self.store
    }

    /// `searchDebounceInterval` only folds a burst of keystrokes into one
    /// query; anything longer reads as lag. Tests pass `.zero`.
    public init(store: ClipStore, stack: PasteStack, searchDebounceInterval: Duration = .milliseconds(20)) {
        self.store = store
        self.stack = stack
        // A pending refresh surviving prepareForShow/toggleMode is harmless:
        // it re-runs the current (reset) query.
        self.searchDebounceTask = Task { [weak self, searchChannel] in
            for await _ in searchChannel.debounce(for: searchDebounceInterval) {
                await self?.refresh(resetSelection: true)
            }
        }
    }

    public var entryCount: Int {
        self.mode == .history ? self.items.count : self.snippets.count
    }

    /// Bumped on every summon: drops results fetched for an earlier summon,
    /// and scrolls the card strip back to its first card.
    public private(set) var showGeneration = 0

    /// Reset and reload; called every time the drawer is summoned.
    public func prepareForShow() {
        self.query = ""
        self.browserFilter = ClipboardFilter()
        self.pendingBrowserState = nil
        // The first frame paints before this summon's fetch lands, so open on
        // the last recent list rather than whatever the drawer was hidden on
        // (a search, a filter, snippets). It only lacks clips copied since.
        self.items = self.recentItems
        self.selectedIndex = 0
        self.multiSelection = []
        self.mode = .history
        // Hiding the drawer with the palette open must not resurface a stale
        // palette on the next summon.
        self.isPaletteOpen = false
        self.showGeneration += 1
        // No visibility callback: show() always sets the collapsed frame.
        self.previewState = .hidden
        self.reloadResults(beforeFetch: self.beforeInitialRefresh)
    }

    /// While the drawer is visible, any store change (background enrichment,
    /// a new copy, or a retained item) re-runs the current query so cards
    /// update in place. Selection follows the selected item.
    public func startLiveUpdates() {
        guard self.liveUpdateTask == nil else { return }
        self.liveUpdateTask = Task {
            var isInitialEmission = true
            do {
                // A single copy lands as ingest + OCR + enrichment writes in
                // quick succession; debounce folds them into one refresh.
                for try await _ in self.store.observeChangeToken().debounce(for: .milliseconds(100)) {
                    // prepareForShow already loaded the initial list.
                    if isInitialEmission {
                        isInitialEmission = false
                        continue
                    }
                    // While a new query is pending, the selection belongs to the
                    // old list; land the way the query's own refresh would.
                    let stale = self.resultsAreStale
                    let selectedID: String? = !stale && self.mode == .history
                        && self.items.indices.contains(self.selectedIndex)
                        ? self.items[self.selectedIndex].id : nil
                    await self.refresh(resetSelection: stale, followItemID: selectedID)
                }
            } catch {
                // Observation only fails if the database is gone.
            }
        }
    }

    public func stopLiveUpdates() {
        self.liveUpdateTask?.cancel()
        self.liveUpdateTask = nil
        // A hidden drawer doesn't paste.
        self.pendingAction = nil
    }

    public func toggleMode() {
        self.mode = self.mode == .history ? .snippets : .history
        self.query = ""
        self.browserFilter = ClipboardFilter()
        self.pendingBrowserState = nil
        self.selectedIndex = 0
        self.multiSelection = []
        self.reloadResults()
    }

    /// Debounced refresh for a query edit. The cards stay on the previous
    /// query until it lands, and a commit held for an earlier keystroke is
    /// dropped: the user kept typing past it.
    public func scheduleSearch() {
        self.resultsAreStale = true
        self.pendingAction = nil
        Task { [searchChannel] in await searchChannel.send(()) }
    }

    public func applyBrowserState(_ state: ClipboardBrowserHandoff) {
        self.mode = .history
        self.query = state.query
        self.browserFilter = state.filter
        self.pendingBrowserState = state
        self.selectedIndex = 0
        self.multiSelection = []
        self.closePalette()
        self.closePreview()
        self.reloadResults()
    }

    /// Refetches straight away, without the keystroke debounce, for inputs
    /// that just changed: a summon, a mode toggle, a browser handoff, a jump.
    /// The cards are stale until it lands, and a commit held for the old
    /// inputs is dropped. `internal`: also called from `jump(toItemID:)` in
    /// the multi-selection extension.
    func reloadResults(followItemID: String? = nil, beforeFetch: (() async -> Void)? = nil) {
        self.resultsAreStale = true
        self.pendingAction = nil
        self.searchTask?.cancel()
        self.searchTask = Task {
            await beforeFetch?()
            await self.refresh(resetSelection: followItemID == nil, followItemID: followItemID)
        }
    }

    /// Re-runs the current query. `internal`: also called from the
    /// multi-selection (`jump(toItemID:)`) and paste-action
    /// (`togglePinSelected`/`deleteSelected`) extensions in other files.
    func refresh(resetSelection: Bool = true, followItemID: String? = nil) async {
        let query = self.query
        let mode = self.mode
        let filter = self.browserFilter
        let generation = self.showGeneration
        // Results only land if nothing they were fetched for changed meanwhile.
        let isCurrent = {
            !Task.isCancelled && self.query == query && self.mode == mode
                && self.browserFilter == filter && self.showGeneration == generation
        }
        // Capture the multi-selected rows' identities before the list is
        // replaced, so a live update that inserts/removes rows moves the
        // selection with its items instead of leaving stale indices that would
        // make a multi-item action operate on rows the user never picked.
        let priorMultiIDs = Set(
            self.multiSelection
                .filter { self.items.indices.contains($0) }
                .map { self.items[$0].id }
        )
        do {
            switch mode {
            case .history:
                let results = try await self.store.queryHistory(query, filter: filter, limit: 100)
                guard isCurrent() else { return }
                self.items = results
                if filter == ClipboardFilter(), query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.recentItems = results
                }
            case .snippets:
                let results = try await self.store.searchSnippets(query)
                guard isCurrent() else { return }
                self.snippets = results
            }
        } catch {
            guard isCurrent() else { return }
            self.items = []
            self.snippets = []
        }
        self.restoreSelection(query: query, filter: filter, followItemID: followItemID,
                              priorMultiIDs: priorMultiIDs, resetSelection: resetSelection)
        // A live update may have removed the item being previewed.
        if self.previewState != .hidden, self.selectedItem == nil {
            self.closePreview()
        }
        // The cards match the query again: run the commit that waited for them.
        self.resultsAreStale = false
        if let action = self.pendingAction {
            self.pendingAction = nil
            self.performPanelAction(action)
        }
    }

    private func restoreSelection(
        query: String, filter: ClipboardFilter, followItemID: String?, priorMultiIDs: Set<String>, resetSelection: Bool
    ) {
        let pending = self.pendingBrowserState
        let selectionID = pending?.query == query && pending?.filter == filter
            ? pending?.selectedItemID : followItemID
        self.pendingBrowserState = nil
        if let selectionID, let index = self.items.firstIndex(where: { $0.id == selectionID }) {
            self.selectedIndex = index
            self.multiSelection = self.remapSelection(to: priorMultiIDs)
        } else if resetSelection {
            self.selectedIndex = 0
            self.multiSelection = []
        } else {
            self.selectedIndex = min(self.selectedIndex, max(self.entryCount - 1, 0))
            self.multiSelection = self.remapSelection(to: priorMultiIDs)
        }
    }
}
