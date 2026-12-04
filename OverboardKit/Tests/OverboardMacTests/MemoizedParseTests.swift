import os
@testable import OverboardMac
import Testing

struct MemoizedParseTests {
    /// The launcher reads quicklinks and app aliases on every keystroke, so
    /// the parse is cached — but an edit in Settings must take effect on the
    /// very next read, not stay hidden behind the cached value.
    @Test func reparsesOnlyWhenTheRawTextChanges() {
        let parses = OSAllocatedUnfairLock(initialState: 0)
        let memo = MemoizedParse { raw in
            parses.withLock { $0 += 1 }
            return raw.uppercased()
        }

        #expect(memo.value(for: "sm = Sublime Merge") == "SM = SUBLIME MERGE")
        #expect(memo.value(for: "sm = Sublime Merge") == "SM = SUBLIME MERGE")
        #expect(parses.withLock { $0 } == 1)

        #expect(memo.value(for: "vs = Visual Studio Code") == "VS = VISUAL STUDIO CODE")
        #expect(parses.withLock { $0 } == 2)
    }
}
