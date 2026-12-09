import AppKit
import OverboardCore
@testable import OverboardUI
import Testing

/// What the drawer holds on to while nobody is looking at it.
@MainActor
struct CardMemoryTests {
    @Test func appIconCachesAreBounded() {
        #expect(AppIconCache.shared.countLimits == (AppIconCache.countLimit, AppIconCache.countLimit))
        #expect(AppIconCache.countLimit == 128)
    }

    @Test func idleTrimDropsThumbnailsAndHighlightsButKeepsSwatches() async {
        let cache = CardMediaCache()
        self.fill(cache)
        cache.scheduleIdleTrim(after: .milliseconds(20))
        await cache.idleTrim?.value
        #expect(cache.thumbnail(for: "clip", maxPixel: 10) == nil)
        #expect(cache.highlight(for: "clip", dark: false) == nil)
        #expect(cache.swatch(for: "clip") != nil)
    }

    @Test func resummonCancelsThePendingTrim() async throws {
        let cache = CardMediaCache()
        self.fill(cache)
        cache.scheduleIdleTrim(after: .seconds(60))
        let pending = try #require(cache.idleTrim)
        cache.cancelIdleTrim()
        #expect(cache.idleTrim == nil)
        await pending.value
        #expect(cache.thumbnail(for: "clip", maxPixel: 10) != nil)
        #expect(cache.highlight(for: "clip", dark: false) != nil)
    }

    @Test func offscreenCardsDeferSyntaxHighlighting() async throws {
        let store = try Fixtures.store()
        var code = try #require(await store.ingest(Fixtures.textSnapshot("let hidden = true")))
        code.category = "code"
        await ItemCardView(item: code, index: 0, isSelected: false, store: store, isPanelVisible: false).loadMedia()
        #expect(CardMediaCache.shared.highlight(for: code.id, dark: false) == nil)

        await ItemCardView(item: code, index: 0, isSelected: false, store: store).loadMedia()
        let highlighted = try #require(CardMediaCache.shared.highlight(for: code.id, dark: false))
        // Once cached, even an offscreen card draws it.
        let offscreen = ItemCardView(item: code, index: 0, isSelected: false, store: store, isPanelVisible: false)
        #expect(offscreen.miniCode === highlighted)
    }

    @Test func hidingTheDrawerMarksItOffscreen() throws {
        let controller = try OverlayController(store: Fixtures.store(), stack: PasteStack())
        #expect(controller.viewModel.isPanelVisible)
        controller.hide()
        #expect(!controller.viewModel.isPanelVisible)
    }

    private func fill(_ cache: CardMediaCache) {
        cache.setThumbnail(NSImage(size: NSSize(width: 10, height: 10)), for: "clip", maxPixel: 10)
        cache.setHighlight(NSAttributedString(string: "code"), for: "clip", dark: false)
        cache.setSwatch(.red, for: "clip")
    }
}
