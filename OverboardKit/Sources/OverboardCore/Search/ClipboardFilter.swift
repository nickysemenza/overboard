import Foundation

public struct ClipboardFilter: Sendable, Equatable {
    public enum Period: String, CaseIterable, Sendable {
        case all = "Any time", today = "Today", week = "Past week", month = "Past month"

        public func cutoff(now: Date = .now) -> Date? {
            switch self {
            case .all: nil
            case .today: Calendar.current.startOfDay(for: now)
            case .week: now.addingTimeInterval(-7 * 86400)
            case .month: now.addingTimeInterval(-30 * 86400)
            }
        }
    }

    public var kind: ItemKind?
    public var source: String?
    public var period: Period = .all
    public var pinnedOnly = false

    public init() {}

    /// In-memory twin of `ClipStore.browseHistory`'s filter SQL, for rows that
    /// never ran through it (semantic matches). Secrets never match.
    func matches(_ item: ClipItem, now: Date = .now) -> Bool {
        if let kind, item.kind != kind {
            return false
        }
        if let source, item.sourceAppName != source {
            return false
        }
        if let cutoff = self.period.cutoff(now: now), item.lastUsedAt < cutoff {
            return false
        }
        if self.pinnedOnly, !item.isPinned {
            return false
        }
        return !item.isSecret
    }
}
