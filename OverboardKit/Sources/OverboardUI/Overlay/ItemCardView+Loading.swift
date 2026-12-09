import ImageIO
import OverboardCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Thumbnail / preview loading

extension ItemCardView {
    static let thumbnailMaxPixel = 480

    // What the card draws: the media this card loaded, else what an earlier
    // card for the same clip left in `CardMediaCache`. A re-created card (the
    // strip after a search, a mode toggle, a lazy scroll) draws on its first
    // frame instead of flashing a placeholder until `.task` runs. The loaded
    // value still wins so an eviction never blanks a card that is on screen.

    var thumbnail: NSImage? {
        self.loadedThumbnail
            ?? CardMediaCache.shared.thumbnail(for: self.item.id, maxPixel: Self.thumbnailMaxPixel)
    }

    var miniCode: NSAttributedString? {
        guard self.showsMiniCode else { return nil }
        return self.loadedMiniCode ?? CardMediaCache.shared.highlight(
            for: self.item.id,
            dark: self.colorScheme == .dark
        )
    }

    var swatch: NSColor? {
        self.loadedSwatch ?? CardMediaCache.shared.swatch(for: self.item.id)
    }

    /// Code clips get a syntax-highlighted card body; secrets never do.
    private var showsMiniCode: Bool {
        self.item.kind == .text && !self.item.isSecret && self.item.category == "code"
    }

    /// Fills in whatever media the card is still missing. Runs again whenever
    /// the item changes, since cards now outlive a summon: a live update that
    /// adds a link's favicon or recategorizes a clip as code lands in place.
    func loadMedia() async {
        switch self.item.kind {
        case .image:
            await self.loadImageThumbnail()
        case .text:
            if self.loadedMiniCode == nil {
                await self.loadCodeHighlight()
            }
        case .color:
            await self.loadColorSwatch()
        case .link:
            self.loadLinkImages()
        case .file:
            break
        }
    }

    private func loadImageThumbnail() async {
        guard self.loadedThumbnail == nil else { return }
        if let cached = self.thumbnail {
            self.loadedThumbnail = cached
            return
        }
        guard let rep = try? await store.representations(for: item.id)
            .first(where: { $0.uti == WellKnownUTI.png })
        else { return }
        // Downsample straight off the blob file when possible so a large
        // image never fully inflates in memory just to draw a small card.
        let image: NSImage? = if let url = await store.blobURL(for: rep),
                                 let cgImage = ImageDownsampler.downsampledImage(
                                     fromURL: url, maxPixel: Self.thumbnailMaxPixel
                                 )
        {
            NSImage(cgImage: cgImage, size: .zero)
        } else if let data = try? await store.payload(for: rep) {
            Self.thumbnail(from: data, maxPixel: Self.thumbnailMaxPixel)
        } else {
            nil
        }
        guard let image else { return }
        CardMediaCache.shared.setThumbnail(image, for: self.item.id, maxPixel: Self.thumbnailMaxPixel)
        self.loadedThumbnail = image
    }

    /// Highlights for the current appearance, so it also serves a light/dark
    /// flip (see the `colorScheme` `onChange` in ItemCardView.swift). An
    /// offscreen card takes only an already-cached highlight; computing one
    /// waits for `isPanelVisible`, so a prewarmed drawer never boots the
    /// highlighter's JavaScript engine.
    func loadCodeHighlight() async {
        guard self.showsMiniCode else { return }
        let dark = self.colorScheme == .dark
        if let cached = CardMediaCache.shared.highlight(for: self.item.id, dark: dark) {
            self.loadedMiniCode = cached
            return
        }
        guard self.isPanelVisible,
              let text = try? await store.plainText(for: item.id),
              let highlighted = await CodeHighlighter.highlight(String(text.prefix(500)), dark: dark)
        else { return }
        CardMediaCache.shared.setHighlight(highlighted, for: self.item.id, dark: dark)
        guard !Task.isCancelled, (self.colorScheme == .dark) == dark else { return }
        self.loadedMiniCode = highlighted
    }

    private func loadColorSwatch() async {
        guard self.loadedSwatch == nil else { return }
        if let cached = self.swatch {
            self.loadedSwatch = cached
            return
        }
        guard let rep = try? await store.representations(for: item.id)
            .first(where: { $0.uti == WellKnownUTI.color }),
            let data = try? await store.payload(for: rep),
            let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data)
        else { return }
        CardMediaCache.shared.setSwatch(color, for: self.item.id)
        self.loadedSwatch = color
    }

    /// Already-fetched bytes on the model — just decode once here instead of
    /// on every body evaluation.
    private func loadLinkImages() {
        if self.faviconImage == nil, let data = item.faviconData, !data.isEmpty {
            self.faviconImage = NSImage(data: data)
        }
        if self.linkPreviewImage == nil, let data = item.previewImageData, !data.isEmpty {
            self.linkPreviewImage = NSImage(data: data)
        }
    }

    nonisolated static func thumbnail(from data: Data, maxPixel: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cgImage, size: .zero)
    }
}

// MARK: - Drag out

extension ItemCardView {
    /// Builds a provider whose payloads load lazily from the store when the
    /// drop target asks for them.
    nonisolated static func dragProvider(for item: ClipItem, store: ClipStore) -> NSItemProvider {
        let provider = NSItemProvider()

        func register(typeID: String, uti: String, transform: (@Sendable (Data) -> Data?)? = nil) {
            provider.registerDataRepresentation(
                forTypeIdentifier: typeID,
                visibility: .all
            ) { completion in
                Task {
                    do {
                        let reps = try await store.representations(for: item.id)
                        guard let rep = reps.first(where: { $0.uti == uti }) else {
                            completion(nil, CocoaError(.fileNoSuchFile))
                            return
                        }
                        let data = try await store.payload(for: rep)
                        completion(transform?(data) ?? data, nil)
                    } catch {
                        completion(nil, error)
                    }
                }
                return nil
            }
        }

        switch item.kind {
        case .text:
            register(typeID: UTType.utf8PlainText.identifier, uti: WellKnownUTI.plainText)
            register(typeID: UTType.rtf.identifier, uti: WellKnownUTI.rtf)
        case .link:
            register(typeID: UTType.url.identifier, uti: WellKnownUTI.plainText)
            register(typeID: UTType.utf8PlainText.identifier, uti: WellKnownUTI.plainText)
        case .image:
            register(typeID: UTType.png.identifier, uti: WellKnownUTI.png)
        case .file:
            // Drag carries the first file's URL; multi-file drag-out can come later.
            register(typeID: UTType.fileURL.identifier, uti: WellKnownUTI.fileURLs) { data in
                guard let strings = try? JSONDecoder().decode([String].self, from: data),
                      let first = strings.first
                else { return nil }
                return Data(first.utf8)
            }
        case .color:
            break
        }
        return provider
    }
}
