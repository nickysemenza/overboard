import Foundation

public enum LauncherScope: String, CaseIterable, Sendable, Identifiable {
    case all = "All", files = "Files", clipboard = "Clipboard", apps = "Apps"

    public var id: String {
        self.rawValue
    }

    public func includes(_ result: LauncherResult) -> Bool {
        switch (self, result) {
        case (.all, _), (.files, .file), (.clipboard, .clip), (.apps, .app): true
        default: false
        }
    }
}

/// Comparable across providers. How well the text matches is the heaviest
/// input to `LauncherScore`, not the whole ordering (see `LauncherRanking.sorted`).
public struct SearchMatch: Sendable, Equatable {
    public enum Tier: Int, Comparable, Sendable {
        case exact, prefix, words, substring, fuzzy, related

        public static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let tier: Tier
    public let highlights: [NSRange]

    public init(tier: Tier, highlights: [NSRange] = []) {
        self.tier = tier
        self.highlights = highlights
    }
}

/// Shared, deterministic matching for filenames, paths, apps and launcher rows.
public enum SearchMatcher {
    public static func tokens(_ text: String) -> [String] {
        AppMatcher.fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// FTS tokenizers discard punctuation. Preserve programming-language
    /// queries such as c++ and c# instead of treating them as the prefix c.
    public static func literalTerm(_ query: String) -> String? {
        let term = AppMatcher.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        return !term.contains(where: \.isWhitespace) && (term.contains("+") || term.contains("#")) ? term : nil
    }

    public struct PreparedQuery: Sendable {
        let needle: String
        let tokens: [String]
        let literal: String?

        public init(_ query: String) {
            self.needle = AppMatcher.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
            self.tokens = SearchMatcher.tokens(self.needle)
            self.literal = SearchMatcher.literalTerm(self.needle)
        }

        /// For callers holding only folded text. Without the original casing
        /// there are no CamelCase words or initials to match.
        public func tier(foldedTitle: String, foldedContext: String) -> SearchMatch.Tier? {
            self.tier(name: foldedTitle, context: foldedContext, raw: nil)
        }

        /// File indexes already persist folded fields, so this avoids
        /// re-folding them for every retrieved candidate. The raw `title` and
        /// `context` are split into CamelCase words only when a token misses
        /// every plain word: "view" in DrawerViewModel.swift, or "dvm" as its
        /// initials.
        public func tier(
            title: String, foldedTitle: String, context: String, foldedContext: String
        ) -> SearchMatch.Tier? {
            self.tier(name: foldedTitle, context: foldedContext, raw: (title, context))
        }

        private func tier(
            name: String, context: String, raw: (title: String, context: String)?
        ) -> SearchMatch.Tier? {
            guard !self.needle.isEmpty else { return .related }
            if name == self.needle || (name as NSString).deletingPathExtension == self.needle {
                return .exact
            }
            if name.hasPrefix(self.needle) {
                return .prefix
            }
            if let literal {
                return (name + " " + context).contains(literal) ? .substring : nil
            }
            guard !self.tokens.isEmpty else { return name.contains(self.needle) ? .substring : nil }
            return self.wordsTier(name: name, context: context, raw: raw)
        }

        /// Every token must start a word, sit inside one (three or more
        /// letters) or be a typo of one (four or more); the weakest decides.
        private func wordsTier(
            name: String, context: String, raw: (title: String, context: String)?
        ) -> SearchMatch.Tier? {
            let words = (name + " " + context).split { !$0.isLetter && !$0.isNumber }.map(String.init)
            lazy var camelWords = raw.map { SearchMatcher.words(in: $0.title + " " + $0.context) } ?? []
            var tier = SearchMatch.Tier.words
            for token in self.tokens {
                if words.contains(where: { $0.hasPrefix(token) }) {
                    continue
                }
                // Only a miss pays for CamelCase splitting.
                if camelWords.contains(where: { $0.hasPrefix(token) }) {
                    continue
                }
                if self.tokens.count == 1, Self.isInitials(token, of: raw?.title) {
                    return .words
                }
                if token.count >= 3, words.contains(where: { $0.contains(token) }) {
                    tier = max(tier, .substring)
                    continue
                }
                if token.count >= 4, (words + camelWords).contains(where: { SearchMatcher.isTypo(token, of: $0) }) {
                    tier = .fuzzy
                    continue
                }
                return nil
            }
            return tier
        }

        /// "dvm" for DrawerViewModel.swift: a prefix of the title's word
        /// initials, extension excluded so "rs" doesn't find every Readme.swift.
        private static func isInitials(_ token: String, of title: String?) -> Bool {
            guard let title, token.count >= 2 else { return false }
            let initials = AppMatcher.initials(of: (title as NSString).deletingPathExtension)
            return initials.count > 1 && initials.hasPrefix(token)
        }
    }

    public static func match(query: String, title: String, context: String = "",
                             includeHighlights: Bool = true) -> SearchMatch?
    {
        guard let tier = PreparedQuery(query).tier(
            title: title, foldedTitle: AppMatcher.fold(title),
            context: context, foldedContext: AppMatcher.fold(context)
        ) else { return nil }
        return SearchMatch(tier: tier, highlights: includeHighlights ? self.highlights(in: title, query: query) : [])
    }

    public static func highlights(in text: String, query: String) -> [NSRange] {
        var ranges: [NSRange] = []
        for token in self.literalTerm(query).map({ [$0] }) ?? self.tokens(query) {
            var start = text.startIndex
            while start < text.endIndex,
                  let range = text.range(
                      of: token,
                      options: [.caseInsensitive, .diacriticInsensitive],
                      range: start ..< text.endIndex
                  )
            {
                ranges.append(NSRange(range, in: text))
                start = range.upperBound
            }
        }
        return ranges.sorted { $0.location < $1.location }
    }

    /// One insertion, deletion, substitution or adjacent transposition. Longer
    /// words accept a two-edit distance, but short abbreviations never do.
    /// Shared by file, launcher-row and app matching.
    static func isTypo(_ query: String, of word: String) -> Bool {
        let left = Array(query), right = Array(word)
        let budget = left.count >= 8 ? 2 : 1
        guard abs(left.count - right.count) <= budget else { return false }
        var previous = Array(0 ... right.count)
        var beforePrevious = previous
        for row in 1 ... left.count {
            var current = [row] + Array(repeating: 0, count: right.count)
            for column in 1 ... right.count {
                current[column] = min(
                    current[column - 1] + 1,
                    previous[column] + 1,
                    previous[column - 1] + (left[row - 1] == right[column - 1] ? 0 : 1)
                )
                if row > 1, column > 1, left[row - 1] == right[column - 2], left[row - 2] == right[column - 1] {
                    current[column] = min(current[column], beforePrevious[column - 2] + 1)
                }
            }
            if current.min() ?? 0 > budget {
                return false
            }
            beforePrevious = previous
            previous = current
        }
        return previous[right.count] <= budget
    }
}

public enum LauncherRanking {
    public static func match(for result: LauncherResult, query: String,
                             aliases: [String: String] = [:]) -> SearchMatch
    {
        switch result {
        case let .app(name, _):
            self.matchApp(name: name, query: query, aliases: aliases)
        case let .file(name, url, _):
            SearchMatcher.match(query: query, title: name, context: url.deletingLastPathComponent().path)
                ?? SearchMatch(tier: .related)
        case let .clip(item):
            SearchMatcher.match(
                query: ParsedQuery.parse(query).text,
                title: item.previewText ?? "",
                context: [item.aiTitle, item.linkTitle, item.sourceTitle].compactMap(\.self).joined(separator: " ")
            )
                ?? SearchMatch(tier: .related)
        case let .snippet(item):
            SearchMatcher
                .match(query: query, title: item.title, context: item.body) ?? SearchMatch(tier: .related)
        case let .systemSetting(name, _):
            self.matchNameOrAcronym(name: name, query: query)
        case let .systemAction(action):
            SearchMatcher.match(query: query, title: action.title, context: action.keywords)
                ?? SearchMatch(tier: .related)
        case let .audioOutput(device):
            SearchMatcher.match(query: query, title: device.name, context: "audio output speaker sound")
                ?? SearchMatch(tier: .related)
        default: SearchMatch(tier: .related)
        }
    }

    /// An app's alias (exact, configured in Settings) wins outright; short of
    /// that it's a name/acronym match like `.systemSetting`.
    private static func matchApp(name: String, query: String, aliases: [String: String]) -> SearchMatch {
        if let target = aliases[AppMatcher.fold(query)], AppMatcher.fold(name).hasPrefix(AppMatcher.fold(target)) {
            return SearchMatch(tier: .exact)
        }
        return self.matchNameOrAcronym(name: name, query: query)
    }

    /// Shared by `.app` and `.systemSetting` (the two kinds `AppMatcher.score`
    /// understands): a full acronym — every initial typed, e.g. "sm" for
    /// "Sublime Merge" — ranks with prefix matches rather than the weaker
    /// `.words` tier partial-initials and word matches share. Never `.exact`:
    /// that would reorder the Apps list itself (e.g. "st" → Sublime Text over
    /// Stickies) and let an acronym beat a file whose name literally is the
    /// query — see `exactStemFileStillBeatsUnlearnedAcronym`. An app typo
    /// ("salck") the word matcher can't place still ranks, at `.fuzzy`.
    private static func matchNameOrAcronym(name: String, query: String) -> SearchMatch {
        let match = AppMatcher.score(query: query, name: name)
        if match == .initials {
            return SearchMatch(tier: AppMatcher.isFullAcronym(query, of: name) ? .prefix : .words)
        }
        return SearchMatcher.match(query: query, title: name) ?? SearchMatch(tier: match == .typo ? .fuzzy : .related)
    }

    /// Ordering, most to least significant: fixed `priority` (-1 kinds, then
    /// exact-query picks, then everything else, then the fixed low-priority
    /// kinds) → exact-query `usage` desc → blended `LauncherScore` (with a
    /// repeat-name penalty) → frecency → kind rank (app, then file, then
    /// everything else) → original index, so a stable provider order is the
    /// last resort rather than the first.
    public static func sorted(
        _ results: [LauncherResult],
        query: String,
        aliases: [String: String] = [:],
        context: LauncherSearchContext = LauncherSearchContext()
    ) -> [LauncherResult] {
        self.ranked(
            results.map { ($0, self.match(for: $0, query: query, aliases: aliases).tier) },
            query: query, context: context
        )
    }

    /// `sorted` for rows whose tier the caller already knows — the file index
    /// computes tiers from pre-folded columns — so both stages order rows by
    /// the same rules.
    static func ranked(
        _ rows: [(result: LauncherResult, tier: SearchMatch.Tier)],
        query: String,
        context: LauncherSearchContext
    ) -> [LauncherResult] {
        let scored = rows.enumerated().map { index, row in
            Ranked(
                index: index, result: row.result,
                priority: self.priority(row.result, usage: context.usage),
                usage: context.usage[row.result.id, default: 0],
                score: LauncherScore.value(for: row.result, tier: row.tier, query: query, context: context),
                frecency: context.frecency(row.result.id)
            )
        }
        return self.penalizingRepeatNames(scored.sorted(by: Ranked.precedes)).map(\.result)
    }

    private struct Ranked {
        let index: Int
        let result: LauncherResult
        let priority: Int
        let usage: Int
        var score: Double
        let frecency: Double

        static func precedes(_ left: Self, _ right: Self) -> Bool {
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            if left.usage != right.usage {
                return left.usage > right.usage
            }
            if left.score != right.score {
                return left.score > right.score
            }
            if left.frecency != right.frecency {
                return left.frecency > right.frecency
            }
            let leftKind = LauncherRanking.kindRank(left.result), rightKind = LauncherRanking.kindRank(right.result)
            if leftKind != rightKind {
                return leftKind < rightKind
            }
            return left.index < right.index
        }
    }

    /// Sinks the second and later files sharing a display name (six
    /// `not.json`s from sibling test folders) below other matches. Exact-query
    /// picks keep their place: the penalty only touches unpinned rows.
    private static func penalizingRepeatNames(_ rows: [Ranked]) -> [Ranked] {
        var seen: [String: Int] = [:]
        var changed = false
        let penalized = rows.map { row -> Ranked in
            guard case let .file(name, _, _) = row.result else { return row }
            let key = AppMatcher.fold(name)
            let repeats = seen[key, default: 0]
            seen[key] = repeats + 1
            guard repeats > 0, row.usage == 0 else { return row }
            var row = row
            row.score -= min(LauncherScore.repeatPenaltyCap, LauncherScore.repeatPenalty * Double(repeats))
            changed = true
            return row
        }
        return changed ? penalized.sorted(by: Ranked.precedes) : penalized
    }

    /// -1 kinds always lead, regardless of query match. Otherwise an
    /// exact-query pick (`usage[id] > 0`) sits in slot 0 — still below those
    /// fixed kinds — and every other row in slot 1, ordered by score.
    private static func priority(_ result: LauncherResult, usage: [String: Int]) -> Int {
        switch result {
        case .command, .calculation, .quicklink, .shellCommand: -1
        case .webSearch: 10
        case .askAI: 11
        case .calendarEvent: 12
        case .nowPlaying: 13
        default: usage[result.id, default: 0] > 0 ? 0 : 1
        }
    }

    /// Apps first, then files, then everything else. States as a rule what
    /// used to be an accident of `instant + buckets` provider ordering (apps
    /// land in `instant`, files in a later secondary bucket), for rows that
    /// still tie after usage, score and frecency.
    fileprivate static func kindRank(_ result: LauncherResult) -> Int {
        switch result {
        case .app: 0
        case .file: 1
        default: 2
        }
    }
}
