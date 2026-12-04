import AppKit
import OverboardCore
@testable import OverboardMac
import Testing

extension PastebackSessionTests {
    @Test func frontmostTargetSkipsActivationAndWaitsTheShortDelay() async throws {
        let board = self.board()
        defer { board.releaseGlobally() }
        var activations = 0
        var sleeps: [Duration] = []
        var dispatches = 0
        let service = try PastebackService(
            store: self.makeStore(), pasteboard: board, isTrusted: { true },
            activate: { _ in activations += 1; return true },
            isTargetActive: { _ in true },
            dispatch: { dispatches += 1; return true },
            sleep: { sleeps.append($0) },
            activeDispatchDelay: .milliseconds(7), activationDispatchDelay: .milliseconds(70)
        )
        let outcome = await service.pasteText("selected", into: NSRunningApplication.current, restoreClipboard: false)
        #expect(outcome == .dispatched)
        #expect(activations == 0)
        #expect(sleeps == [.milliseconds(7)])
        #expect(dispatches == 1)
    }

    @Test func frontmostTargetThatLosesFocusDuringTheWaitIsNotPasted() async throws {
        let board = self.board()
        defer { board.releaseGlobally() }
        self.write("original", to: board)
        var frontmost = true
        var dispatches = 0
        let service = try PastebackService(
            store: self.makeStore(), pasteboard: board, isTrusted: { true },
            isTargetActive: { _ in frontmost },
            dispatch: { dispatches += 1; return true },
            sleep: { _ in frontmost = false }
        )
        let outcome = await service.pasteText("selected", into: NSRunningApplication.current, restoreClipboard: true)
        #expect(outcome == .failed)
        #expect(dispatches == 0)
        #expect(board.string(forType: .string) == "original")
    }

    @Test func backgroundTargetIsActivatedAndWaitsTheActivationDelay() async throws {
        let board = self.board()
        defer { board.releaseGlobally() }
        let target = NSRunningApplication.current
        var activated: [NSRunningApplication?] = []
        var sleeps: [Duration] = []
        var dispatches = 0
        let service = try PastebackService(
            store: self.makeStore(), pasteboard: board, isTrusted: { true },
            activate: { activated.append($0); return true },
            isTargetActive: { _ in !activated.isEmpty },
            dispatch: { dispatches += 1; return true },
            sleep: { sleeps.append($0) },
            activeDispatchDelay: .milliseconds(7), activationDispatchDelay: .milliseconds(70)
        )
        #expect(await service.pasteText("selected", into: target, restoreClipboard: false) == .dispatched)
        #expect(activated == [target])
        #expect(sleeps == [.milliseconds(70)])
        #expect(dispatches == 1)
    }
}
