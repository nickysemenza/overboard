import Foundation

/// The cache behind AppIndex and SettingsPaneIndex: entries from a cheap scan,
/// fresh for `maxAge`. Every read during a scan, cold or stale, waits on that
/// same scan instead of starting another.
final class ScanCache<Entry: Sendable> {
    private let maxAge: Duration
    private let scanner: @Sendable () async -> [Entry]
    private var entries: [Entry] = []
    private var scannedAt: ContinuousClock.Instant?
    private var scanTask: Task<[Entry], Never>?

    init(maxAge: Duration = .seconds(300), scanner: @escaping @Sendable () async -> [Entry]) {
        self.maxAge = maxAge
        self.scanner = scanner
    }

    func read() async -> [Entry] {
        if self.isFresh {
            return self.entries
        }
        return await self.scan().value
    }

    /// Starts a scan without waiting for it when the cache is cold or stale.
    func warm() {
        if !self.isFresh {
            _ = self.scan()
        }
    }

    private var isFresh: Bool {
        guard let scannedAt else { return false }
        return ContinuousClock.now - scannedAt < self.maxAge
    }

    private func scan() -> Task<[Entry], Never> {
        if let scanTask {
            return scanTask
        }
        let scanner = self.scanner
        let task = Task {
            let scanned = await scanner()
            self.entries = scanned
            self.scannedAt = .now
            self.scanTask = nil
            return scanned
        }
        self.scanTask = task
        return task
    }
}
