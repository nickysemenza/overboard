import Foundation
import os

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
        self.fold(string, locale: .current)
    }

    /// `fold(_:)` under an explicit locale. Pure ASCII skips Foundation (an
    /// ICU round trip of several microseconds, paid for every indexed path):
    /// it folds to its lowercase in every locale except the Turkic ones,
    /// where "I" folds to dotless "ı", so text holding an "I" asks the locale.
    static func fold(_ string: String, locale: Locale) -> String {
        var hasUppercase = false, hasCapitalI = false
        for byte in string.utf8 {
            if byte >= 0x80 {
                return string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
            }
            if byte &- UInt8(ascii: "A") < 26 {
                hasUppercase = true
                hasCapitalI = hasCapitalI || byte == UInt8(ascii: "I")
            }
        }
        guard hasUppercase else { return string }
        if hasCapitalI, self.foldsCapitalIToDotless(locale) {
            return string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        }
        return String(unsafeUninitializedCapacity: string.utf8.count) { buffer in
            for (offset, byte) in string.utf8.enumerated() {
                buffer[offset] = byte &- UInt8(ascii: "A") < 26 ? byte | 0x20 : byte
            }
            return string.utf8.count
        }
    }

    /// The last locale asked about and its answer: `Locale.current` rarely
    /// changes, and reading its identifier is far cheaper than folding.
    private static let dotlessCache = OSAllocatedUnfairLock<(identifier: String, dotless: Bool)?>(
        initialState: nil
    )

    private static func foldsCapitalIToDotless(_ locale: Locale) -> Bool {
        let identifier = locale.identifier
        if let cached = self.dotlessCache.withLock({ $0 }), cached.identifier == identifier {
            return cached.dotless
        }
        let dotless = "I".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != "i"
        self.dotlessCache.withLock { $0 = (identifier, dotless) }
        return dotless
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
