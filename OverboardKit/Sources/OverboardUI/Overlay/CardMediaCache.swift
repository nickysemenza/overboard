import AppKit

/// Decoded card media: downsampled image thumbnails, highlighted mini-code,
/// and unarchived color swatches, shared by every card drawn for the same
/// clip. The strip re-creates a card whenever a search narrows and then widens
/// it, the mode toggles, or the lazy stack scrolls it back in; reading through
/// this cache lets that card draw its media on the first frame instead of
/// showing a placeholder while it goes back to SQLite, ImageIO, or
/// Highlightr. Backed by `NSCache`, like `AppIconCache`, so entries are
/// evicted under memory pressure instead of living for the whole process.
@MainActor
final class CardMediaCache {
    static let shared = CardMediaCache()

    private let thumbnails = NSCache<NSString, NSImage>()
    private let highlights = NSCache<NSString, NSAttributedString>()
    private let swatches = NSCache<NSString, NSColor>()
    /// The pending trim, if any. `internal` so tests can await it.
    private(set) var idleTrim: Task<Void, Never>?

    /// The strip lists at most 100 clips, so 120 entries hold a whole summon's
    /// worth with room to spare. Thumbnails are also capped by decoded size:
    /// 48 MB is roughly 80 screenshot-sized 480px tiles.
    init(countLimit: Int = 120, thumbnailByteLimit: Int = 48 << 20) {
        self.thumbnails.countLimit = countLimit
        self.thumbnails.totalCostLimit = thumbnailByteLimit
        self.highlights.countLimit = countLimit
        self.swatches.countLimit = countLimit
    }

    func thumbnail(for itemID: String, maxPixel: Int) -> NSImage? {
        self.thumbnails.object(forKey: "\(itemID):\(maxPixel)" as NSString)
    }

    func setThumbnail(_ image: NSImage, for itemID: String, maxPixel: Int) {
        let bytes = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 0
        self.thumbnails.setObject(image, forKey: "\(itemID):\(maxPixel)" as NSString, cost: bytes)
    }

    /// Highlight colors differ by appearance, so each one is cached separately.
    func highlight(for itemID: String, dark: Bool) -> NSAttributedString? {
        self.highlights.object(forKey: Self.highlightKey(itemID, dark: dark))
    }

    func setHighlight(_ code: NSAttributedString, for itemID: String, dark: Bool) {
        self.highlights.setObject(code, forKey: Self.highlightKey(itemID, dark: dark))
    }

    func swatch(for itemID: String) -> NSColor? {
        self.swatches.object(forKey: itemID as NSString)
    }

    func setSwatch(_ color: NSColor, for itemID: String) {
        self.swatches.setObject(color, forKey: itemID as NSString)
    }

    /// Drops the bulky entries — decoded thumbnails and highlighted code —
    /// while the drawer sits hidden. Swatches are a few bytes each and stay.
    /// Cards still on screen keep the media they loaded themselves.
    func trimForIdle() {
        self.thumbnails.removeAllObjects()
        self.highlights.removeAllObjects()
    }

    /// Trims after `delay` unless `cancelIdleTrim()` runs first: a quick
    /// re-summon keeps every card's media, a drawer left alone gives it back.
    func scheduleIdleTrim(after delay: Duration = .seconds(60)) {
        self.idleTrim?.cancel()
        self.idleTrim = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.trimForIdle()
        }
    }

    func cancelIdleTrim() {
        self.idleTrim?.cancel()
        self.idleTrim = nil
    }

    private static func highlightKey(_ itemID: String, dark: Bool) -> NSString {
        "\(itemID):\(dark ? "dark" : "light")" as NSString
    }
}
