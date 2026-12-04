import AppKit
import OverboardCore
@testable import OverboardUI
import Testing

/// The drawer's summon and search paths: a commit made before the current
/// query's cards land, arrow keys mid-search, the summon hook, and card media
/// shared across re-created cards.
@Suite(.serialized)
@MainActor
struct DrawerPolishTests {
    @Test func returnRightAfterTypingPastesTheMatchNotTheStaleTopCard() async throws {
        let store = try Fixtures.store()
        for text in ["alpha clip", "beta clip"] {
            _ = try await store.ingest(Fixtures.textSnapshot(text))
        }
        let model = DrawerViewModel(store: store, stack: PasteStack(), searchDebounceInterval: .zero)
        model.prepareForShow()
        await model.searchTask?.value
        let staleTop = try #require(model.items.first)
        let target = try #require(model.items.first { $0.id != staleTop.id })
        var pasted: [String] = []
        model.onCommit = { item, _ in pasted.append(item.id) }

        model.query = try String(#require(target.previewText?.split(separator: " ").first))
        model.scheduleSearch()
        model.performPanelAction(.paste)
        #expect(pasted.isEmpty)
        try await self.waitUntil { !model.resultsAreStale }
        #expect(pasted == [target.id])

        // Moving the selection drops a held commit instead of firing it later.
        model.query = ""
        model.scheduleSearch()
        model.performPanelAction(.paste)
        model.moveSelection(1)
        try await self.waitUntil { !model.resultsAreStale }
        #expect(pasted == [target.id])
    }

    @Test func upAndDownArrowsStepThroughCardsWhileTheSearchFieldHasText() throws {
        let controller = try OverlayController(store: Fixtures.store(), stack: PasteStack())
        let model = controller.viewModel
        model.items = ["one", "two", "three"].map { Fixtures.item(preview: "arrow \($0)") }
        func press(_ key: KeyCode, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent? {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                keyCode: key.rawValue
            ))
            return controller.handleKeyDown(event, focus: .search(hasText: true))
        }

        #expect(try press(.rightArrow) != nil, "←/→ stay with the caret")
        #expect(try press(.downArrow) == nil)
        #expect(model.selectedIndex == 1)
        #expect(try press(.downArrow, .shift) == nil)
        #expect(model.selectedItems.map(\.previewText) == ["arrow two", "arrow three"])
        #expect(try press(.upArrow) == nil)
        #expect(model.selectedItems.map(\.previewText) == ["arrow two"])
    }

    @Test func summonHookRunsBeforeTheFirstFetch() async throws {
        let store = try Fixtures.store()
        _ = try await store.ingest(Fixtures.textSnapshot("already in history"))
        let model = DrawerViewModel(store: store, stack: PasteStack())
        var pendingCapture = Fixtures.textSnapshot("captured on summon")
        pendingCapture.capturedAt = Fixtures.date.addingTimeInterval(60)
        var flushed: ClipItem?
        model.beforeInitialRefresh = { [pendingCapture] in
            flushed = try? await store.ingest(pendingCapture)
        }

        model.prepareForShow()
        await model.searchTask?.value
        let item = try #require(flushed)
        #expect(model.items.first?.id == item.id)
    }

    @Test func recreatedCardsDrawCachedMediaWithoutTheStore() async throws {
        let store = try Fixtures.store()
        let png = Fixtures.solidPNG(width: 64, height: 48, red: 0.2, green: 0.4, blue: 0.9)
        let image = try #require(await store.ingest(PasteboardSnapshot(
            reps: [.init(uti: WellKnownUTI.png, data: png)],
            sourceBundleID: nil, sourceAppName: nil, capturedAt: Fixtures.date
        )))
        var code = try #require(await store.ingest(Fixtures.textSnapshot("let total = items.count")))
        code.category = "code"
        for item in [image, code] {
            await ItemCardView(item: item, index: 0, isSelected: false, store: store).loadMedia()
        }

        // Cards for the same clips, on a store that holds none of their bytes.
        let emptyStore = try Fixtures.store()
        let decoded = CardMediaCache.shared.thumbnail(for: image.id, maxPixel: ItemCardView.thumbnailMaxPixel)
        #expect(decoded != nil)
        #expect(ItemCardView(item: image, index: 0, isSelected: false, store: emptyStore).thumbnail === decoded)
        let highlighted = CardMediaCache.shared.highlight(for: code.id, dark: false)
        #expect(highlighted != nil)
        #expect(ItemCardView(item: code, index: 0, isSelected: false, store: emptyStore).miniCode === highlighted)
        #expect(CardMediaCache.shared.highlight(for: code.id, dark: true) == nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }
}
