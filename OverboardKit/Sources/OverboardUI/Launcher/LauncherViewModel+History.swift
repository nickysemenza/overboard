import Foundation
import OverboardCore
import OverboardMac

/// Search history (the recents an empty field lists) and ⌘⌫ deletion of the
/// selected recent or clip.
public extension LauncherViewModel {
    /// Save the current query as the most-recent history entry. Called on every
    /// dismissal (commit / click-outside) and by the first, query-clearing
    /// stage of Esc; no-ops on empty queries and de-dupes, so a double call
    /// (Esc, then `hide`) is harmless.
    func recordCurrentQuery() {
        let trimmed = self.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var updated = BoundedRecents(mostRecentFirst: self.history.reversed(), limit: Self.maxHistory)
        updated.record(trimmed)
        self.history = Array(updated.mostRecentFirst.reversed())
        Defaults[.launcherSearchHistory] = self.history
    }

    /// ⌘⌫: removes the selected recent search (the empty All view) or, in
    /// Clipboard scope, the selected clip. The clip row drops optimistically,
    /// as in the drawer, so key-repeat can't delete the same item twice; the
    /// follow-up search reconciles with the store. Returns whether anything
    /// was deleted, so other rows leave ⌘⌫ to the text field.
    @discardableResult
    func deleteSelectedItem() -> Bool {
        switch self.selectedResult {
        case .recentSearch:
            return self.deleteSelectedRecent()
        case let .clip(item) where self.scope == .clipboard && !self.resultsAreStale:
            guard let store = self.clipboardStore else { return false }
            self.results.remove(at: self.selectedIndex)
            self.selectedIndex = min(self.selectedIndex, max(self.results.count - 1, 0))
            Task {
                try? await store.delete(id: item.id)
                self.scheduleSearch(preserveSelection: true)
            }
            return true
        default:
            return false
        }
    }

    /// Removes the selected recent-search row from history. Returns true only
    /// when a recent was actually deleted; any other row kind is left untouched.
    @discardableResult
    func deleteSelectedRecent() -> Bool {
        guard self.results.indices.contains(self.selectedIndex),
              case let .recentSearch(query) = self.results[self.selectedIndex]
        else { return false }
        var updated = BoundedRecents(mostRecentFirst: self.history.reversed(), limit: Self.maxHistory)
        updated.remove(query)
        self.history = Array(updated.mostRecentFirst.reversed())
        Defaults[.launcherSearchHistory] = self.history
        // Re-render the (still empty-field) recents list; setResults reclamps the
        // selection so it lands on the next row down.
        let oldIndex = self.selectedIndex
        self.setResults(
            self.results.filter {
                if case .app = $0 {
                    true
                } else {
                    false
                }
            }
                + self.history.reversed().prefix(self.maxRecentRows).map { .recentSearch(query: $0) }
        )
        self.selectedIndex = min(oldIndex, max(self.results.count - 1, 0))
        return true
    }

    internal static func normalizedHistory(_ persisted: [String]) -> [String] {
        Array(BoundedRecents(mostRecentFirst: persisted.reversed(), limit: LauncherViewModel.maxHistory).mostRecentFirst
            .reversed())
    }
}
