import Foundation

/// Pure matching/ranking for launcher app search. The app list itself comes
/// from AppIndex (OverboardMac); this decides what a query matches and in
/// what order.
public enum AppMatcher {
    /// Match quality, weakest first (synthesized Comparable uses case order).
    public enum Match: Comparable, Sendable {
        /// One or two edits from the name or one of its words: "salck" → Slack.
        case typo
        case substring
        case initials
        case namePrefix
        case alias
    }

    /// Case- and diacritic-insensitive fold, matching the file index and the
    /// FTS index so "cafe" finds "Café" and the whole launcher session treats
    /// accents the same way for apps, files, clips, and emoji (EmojiMatcher
    /// reuses this — public for that).
    public static func fold(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    /// How `query` matches an app `name`, ignoring user aliases.
    /// "sm" matches "Sublime Merge" via initials without any configuration.
    public static func score(query: String, name: String) -> Match? {
        let foldedQuery = self.fold(query)
        let foldedName = self.fold(name)
        guard !foldedQuery.isEmpty, !foldedName.isEmpty else { return nil }
        if foldedName.hasPrefix(foldedQuery) {
            return .namePrefix
        }
        let words = SearchMatcher.words(in: name)
        if self.acronyms(words: words, foldedName: foldedName)
            .contains(where: { $0.count > 1 && $0.hasPrefix(foldedQuery) })
        {
            return .initials
        }
        if foldedName.contains(foldedQuery) {
            return .substring
        }
        // Edit distance is the costliest check, so it runs last and only for
        // queries long enough that one slip isn't a different word.
        if foldedQuery.count >= 4,
           ([foldedName] + words).contains(where: { SearchMatcher.isTypo(foldedQuery, of: $0) })
        {
            return .typo
        }
        return nil
    }

    /// One initial per word of `SearchMatcher.words(in:)`, so CamelCase
    /// counts as a boundary: "SublimeMerge" → "sm", "XcodeBuild" → "xb",
    /// "T3 Code (Alpha)" → "tca", "1Password for Safari" → "1fs".
    public static func initials(of name: String) -> String {
        String(SearchMatcher.words(in: name).compactMap(\.first))
    }

    /// Whether `query` is every initial of `name`, by either reading in
    /// `acronyms(of:)`.
    static func isFullAcronym(_ query: String, of name: String) -> Bool {
        self.acronyms(words: SearchMatcher.words(in: name), foldedName: self.fold(name)).contains(self.fold(query))
    }

    /// The CamelCase-aware initials plus, when they differ, one initial per
    /// separator-delimited word, so learning "qtp" for "QuickTime Player"
    /// never breaks the "qp" people already type.
    private static func acronyms(words: [String], foldedName: String) -> [String] {
        let camel = String(words.compactMap(\.first))
        let separated = String(foldedName.split { !$0.isLetter && !$0.isNumber }.compactMap(\.first))
        return separated == camel ? [camel] : [camel, separated]
    }

    /// Indices into `names`, best match first, ties broken by shorter then
    /// alphabetical name. `aliases` maps lowercase alias → app-name prefix.
    public static func rank(
        query: String,
        names: [String],
        aliases: [String: String] = [:],
        limit: Int = 5
    ) -> [Int] {
        let foldedQuery = self.fold(query.trimmingCharacters(in: .whitespaces))
        guard !foldedQuery.isEmpty else { return [] }
        let aliasTarget = aliases[foldedQuery].map(self.fold)

        let scored: [(index: Int, match: Match)] = names.enumerated().compactMap { index, name in
            if let target = aliasTarget, self.fold(name).hasPrefix(target) {
                return (index, .alias)
            }
            guard let match = score(query: foldedQuery, name: name) else { return nil }
            return (index, match)
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.match != rhs.match {
                    return lhs.match > rhs.match
                }
                let leftName = names[lhs.index], rightName = names[rhs.index]
                if leftName.count != rightName.count {
                    return leftName.count < rightName.count
                }
                return leftName.localizedCaseInsensitiveCompare(rightName) == .orderedAscending
            }
            .prefix(limit)
            .map(\.index)
    }

    /// Parses the Settings text ("sm = Sublime Merge" per line) into a
    /// lowercase alias → target map. Malformed and #-comment lines are
    /// skipped; later lines win on duplicate aliases.
    public static func parseAliases(_ raw: String) -> [String: String] {
        var aliases: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let separator = trimmed.firstIndex(of: "=") else { continue }
            let alias = self.fold(trimmed[..<separator].trimmingCharacters(in: .whitespaces))
            let target = trimmed[trimmed.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !alias.isEmpty, !target.isEmpty else { continue }
            aliases[alias] = target
        }
        return aliases
    }
}
