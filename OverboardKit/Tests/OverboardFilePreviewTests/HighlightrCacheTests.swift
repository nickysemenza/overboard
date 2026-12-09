import Foundation
@testable import OverboardFilePreview
import Testing

struct HighlightrCacheTests {
    /// Polls instead of sleeping a fixed time: the eviction is queued on a
    /// background queue, so a loaded CI host may run it late.
    private func waitForEviction(of cache: HighlightrCache) async throws -> Bool {
        for _ in 0 ..< 400 where cache.isLoaded {
            try await Task.sleep(for: .milliseconds(10))
        }
        return !cache.isLoaded
    }

    @Test func idleEngineIsEvictedAndBootsAgainOnDemand() async throws {
        let cache = HighlightrCache(idleTimeout: 0.05)
        #expect(!cache.isLoaded)
        let first = await cache.highlight("let x = 1", language: "swift", dark: false)
        #expect(first?.string == "let x = 1")
        #expect(try await self.waitForEviction(of: cache))

        let second = await cache.highlight("let y = 2", language: "swift", dark: true)
        #expect(second?.string == "let y = 2")
        #expect(cache.highlightSync("var z = 3", language: "swift", dark: true)?.string == "var z = 3")
        #expect(try await self.waitForEviction(of: cache))
    }

    @Test func eachHighlightRestartsTheIdleCountdown() async throws {
        let cache = HighlightrCache(idleTimeout: 1)
        _ = await cache.highlight("a", dark: false)
        for _ in 0 ..< 15 {
            try await Task.sleep(for: .milliseconds(100))
            _ = await cache.highlight("b", dark: false)
        }
        // 1.5s since the first highlight, but never a full second idle.
        #expect(cache.isLoaded)
        #expect(try await self.waitForEviction(of: cache))
    }
}
