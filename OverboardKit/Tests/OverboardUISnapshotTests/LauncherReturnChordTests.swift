import AppKit
import Foundation
import OverboardCore
@testable import OverboardUI
import Testing

/// Pure logic, no snapshots. The launcher's Return chords: the keyboard's
/// modifier map, positional parity with `LauncherActions.hint(at:)`, and a
/// Return pressed before its query settles.
@Suite(.serialized)
@MainActor
struct LauncherReturnChordTests {
    private typealias Chord = LauncherViewModel.CommitModifier

    @Test func keyboardFlagsMapToReturnChords() {
        let bound: [(NSEvent.ModifierFlags, Chord)] = [
            ([], .none), (.command, .command), (.option, .option), (.shift, .shift),
            ([.command, .shift], .commandShift), ([.command, .capsLock, .numericPad], .command),
        ]
        for (flags, chord) in bound {
            #expect(Chord(flags: flags) == chord)
        }
        for flags: NSEvent.ModifierFlags in [.control, [.command, .option], [.option, .shift]] {
            #expect(Chord(flags: flags) == nil)
        }
    }

    /// ↩/⌘↩/⌥↩ run the action each row advertises at that position, falling
    /// back to ↩ where a row has fewer actions.
    @Test func returnChordsRunTheActionTheirHintAdvertises() async throws {
        let link = try #require(URL(string: "https://meet.google.com/abc-defg-hij"))
        let event = CalendarEvent(
            eventIdentifier: "evt1", title: "Standup", start: .now, end: .now.addingTimeInterval(1800), url: link
        )
        let table: [(LauncherResult, [LauncherAction])] = [
            (.file(name: "notes.md", url: URL(fileURLWithPath: "/fixture/notes.md")),
             [.open, .revealInFinder, .copyPath]),
            (.app(name: "Notes", url: URL(fileURLWithPath: "/fixture/Notes.app")), [.open, .revealInFinder, .copyPath]),
            (.clip(Fixtures.item(preview: "deploy checklist")), [.paste, .copy, .pastePlain]),
            (.calculation(input: "6 * 7", display: "42"), [.paste, .copy, .paste]),
            (.calendarEvent(event), [.joinMeeting, .copyLink, .openInCalendar]),
            (.nowPlaying(LauncherCommitRoutingFixtures.track), [.copyLink, .openInSpotify, .copyLink]),
        ]
        let chords: [String: Chord] = ["↩": .none, "⌘↩": .command, "⌥↩": .option]
        for (row, expected) in table {
            let model = await LauncherCommitRoutingFixtures.makeViewModel(rows: [row])
            for (index, action) in expected.enumerated() {
                let chord = try #require(LauncherActions.hint(at: index).flatMap { chords[$0] })
                #expect(model.commitTarget(for: chord) == .action(action), "\(row.id) chord \(index)")
            }
            for (index, action) in model.selectedActions.prefix(3).enumerated() {
                let chord = try #require(LauncherActions.hint(at: index).flatMap { chords[$0] })
                #expect(model.commitTarget(for: chord) == .action(action), "\(row.id) hint \(index)")
            }
        }
    }

    /// The keyboard path end to end: flags → chord → the file's effect.
    @Test func keyboardChordsOnAFileOpenRevealAndCopyItsPath() async throws {
        let url = URL(fileURLWithPath: "/fixture/notes.md")
        let model = await LauncherCommitRoutingFixtures.makeViewModel(rows: [.file(name: "notes.md", url: url)])
        var log: [String] = []
        model.onOpenFile = { log.append("open \($0.path)") }
        model.onRevealFile = { log.append("reveal \($0.path)") }
        model.onCopyPath = { log.append("copy \($0)") }
        for flags: NSEvent.ModifierFlags in [[], .command, .option, .shift, [.command, .shift]] {
            try model.commit(modifier: #require(Chord(flags: flags))) { _ in log.append("stack") }
        }
        #expect(log == ["open /fixture/notes.md", "reveal /fixture/notes.md", "copy /fixture/notes.md"])
    }

    /// ↩ on the automatic web row while a file is still on its way waits for
    /// the file instead of searching Google for its name.
    @Test func returnOnTheFallbackRowWaitsForTheSecondaryPass() async {
        let gate = ProviderGate()
        let model = LauncherViewModel(
            secondaryProviders: [GatedEchoProvider(gate: gate, gatedQuery: "report")],
            secondaryDebounceInterval: .zero
        )
        var opened: [String] = []
        var searched = 0
        model.onOpenFile = { opened.append($0.lastPathComponent) }
        model.onOpenWebSearch = { _ in searched += 1 }
        model.query = "report"
        model.scheduleSearch()
        await gate.waitUntilParked()
        guard case .webSearch = model.selectedResult else {
            Issue.record("expected the instant web row selected, got \(String(describing: model.selectedResult))")
            return
        }
        model.commit()
        #expect(opened.isEmpty && searched == 0)
        await gate.release()
        await model.settle()
        #expect(opened == ["report.txt"])
        #expect(searched == 0)
    }

    /// The previous query's list stays on screen until the new one lands, but
    /// ↩ in that window acts on the new results, never the old row.
    @Test func returnOnAStaleListWaitsForTheNewQuery() async {
        let model = LauncherViewModel(instantProviders: [GatedEchoProvider()], secondaryProviders: [])
        model.query = "budget"
        model.scheduleSearch()
        await model.settle()
        var opened: [String] = []
        model.onOpenFile = { opened.append($0.lastPathComponent) }
        model.query = "report"
        model.scheduleSearch()
        #expect(model.selectedResult?.id == "file:/fixture/budget.txt")
        model.commit()
        #expect(opened.isEmpty)
        await model.settle()
        #expect(opened == ["report.txt"])
    }

    /// Typing or moving the selection drops a queued ↩; a row the user picked
    /// themselves, even the web row, runs at once.
    @Test func typingOrMovingCancelsAQueuedReturn() async {
        let gate = ProviderGate()
        let model = LauncherViewModel(
            secondaryProviders: [GatedEchoProvider(gate: gate, gatedQuery: "report")],
            secondaryDebounceInterval: .zero
        )
        var opened: [String] = []
        var searched = 0
        model.onOpenFile = { opened.append($0.lastPathComponent) }
        model.onOpenWebSearch = { _ in searched += 1 }
        model.query = "report"
        model.scheduleSearch()
        await gate.waitUntilParked()
        model.commit() // queued behind the parked file
        model.moveSelection(0) // drops it; the web row is now the user's pick
        model.commit()
        #expect(searched == 1)

        model.query = "budget"
        model.scheduleSearch()
        model.commit() // queued: the list on screen still belongs to "report"
        model.query = "notes"
        model.scheduleSearch()
        await gate.release()
        await model.settle()
        #expect(opened.isEmpty)
        #expect(searched == 1)
    }
}

/// Answers with one file named after the query, parking `gatedQuery` until
/// the test releases it.
private struct GatedEchoProvider: LauncherProvider {
    var gate: ProviderGate?
    var gatedQuery: String?

    func results(for query: String) async -> [LauncherResult] {
        if query == self.gatedQuery {
            await self.gate?.park()
        }
        return [.file(name: query + ".txt", url: URL(fileURLWithPath: "/fixture/" + query + ".txt"))]
    }
}

private actor ProviderGate {
    private var parked: CheckedContinuation<Void, Never>?
    private var watcher: CheckedContinuation<Void, Never>?

    func park() async {
        await withCheckedContinuation { continuation in
            self.parked = continuation
            self.watcher?.resume()
            self.watcher = nil
        }
    }

    func waitUntilParked() async {
        guard self.parked == nil else { return }
        await withCheckedContinuation { self.watcher = $0 }
    }

    func release() {
        self.parked?.resume()
        self.parked = nil
    }
}
