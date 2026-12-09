import CoreServices
import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

struct FileIndexEventFilterTests {
    private let home = FileMetadataScanner.canonicalURL(FileManager.default.homeDirectoryForCurrentUser).path
    private let modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified)

    private func policy() -> FileIndexPathPolicy {
        FileIndexPathPolicy(
            roots: [
                URL(fileURLWithPath: self.home, isDirectory: true),
                URL(fileURLWithPath: self.home + "/Library/CloudStorage/Drive", isDirectory: true),
                URL(fileURLWithPath: "/fixture/external", isDirectory: true),
            ],
            exclusions: ["node_modules", self.home + "/Documents/Skipped"]
        )
    }

    private var samples: [String] {
        [
            "\(self.home)/Documents/report.pdf",
            "\(self.home)/Documents/Skipped/inner.txt",
            "\(self.home)/Documents/Skipped",
            "\(self.home)/Documents/Skipped2/inner.txt",
            "\(self.home)/Documents/proj/node_modules/pkg/index.js",
            "\(self.home)/Documents/proj/.git/HEAD",
            "\(self.home)/.claude/projects/x.jsonl",
            "\(self.home)/.zshrc",
            "\(self.home)/Library/Caches/com.example/blob",
            "\(self.home)/Library/Application Support/App/state.db",
            "\(self.home)/Library",
            "\(self.home)/LibraryNotes/a.txt",
            "\(self.home)/Library/CloudStorage/Drive/Docs/a.txt",
            "\(self.home)/Library/CloudStorage/Drive/.hidden/a.txt",
            "\(self.home)/Library/CloudStorage/Drive/node_modules/a.js",
            "\(self.home)/Library/CloudStorage/Other/a.txt",
            "/fixture/external/a.txt",
            "/fixture/external/dir/",
            "/fixture/elsewhere/a.txt",
            "/fixture/externalish/a.txt",
            "/fixture/external/.cache/a",
            "/",
        ]
    }

    @Test func prefilterAgreesWithPathPolicy() {
        let policy = self.policy()
        let filter = FileIndexEventFilter(policy: policy)
        for path in self.samples {
            let expected = policy.owner(of: URL(fileURLWithPath: path)) != nil
            #expect(filter.accepts(path, flags: self.modified) == expected, "\(path)")
        }
    }

    @Test func gitignoreChangesAreJudgedByTheirDirectory() {
        let policy = self.policy()
        let filter = FileIndexEventFilter(policy: policy)
        // The file is hidden, but its directory is indexed: must pass.
        #expect(filter.accepts("\(self.home)/Documents/proj/.gitignore", flags: self.modified))
        // Same file under a rejected directory must not reach the main actor.
        #expect(!filter.accepts("\(self.home)/Library/Caches/x/.gitignore", flags: self.modified))
        #expect(!filter.accepts("\(self.home)/.nx/.gitignore", flags: self.modified))
        #expect(!filter.accepts("\(self.home)/Documents/proj/node_modules/.gitignore", flags: self.modified))
    }

    @Test func recoveryOnAnAncestorOfANestedRootStillPasses() {
        let filter = FileIndexEventFilter(policy: self.policy())
        let recover = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        // `~/Library` is not indexed, but a subtree rescan of it must re-queue
        // the cloud root nested beneath it.
        #expect(filter.accepts("\(self.home)/Library", flags: recover))
        #expect(!filter.accepts("\(self.home)/Library", flags: self.modified))
        #expect(!filter.accepts("\(self.home)/Library/Caches", flags: recover))
    }

    @Test func decomposedUnicodePathsAreJudgedAfterNormalization() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = directory.appendingPathComponent("Caf\u{E9}", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let canonical = FileMetadataScanner.canonicalURL(root)
        let filter = FileIndexEventFilter(policy: FileIndexPathPolicy(roots: [canonical], exclusions: []))
        let decomposed = canonical.path.decomposedStringWithCanonicalMapping + "/a.txt"
        #expect(filter.accepts(decomposed, flags: self.modified))
    }

    @Test func batchesDropRejectedEventsButKeepTheEventIDAndLostSignal() {
        let filter = FileIndexEventFilter(policy: self.policy())
        let batch = filter.batch(
            paths: ["\(self.home)/Library/Caches/a", "\(self.home)/Documents/a.txt"],
            flags: [self.modified, self.modified], lastEventID: 42
        )
        #expect(batch.paths == ["\(self.home)/Documents/a.txt"])
        #expect(batch.lastEventID == 42)
        #expect(!batch.lost)
        let lost = filter.batch(
            paths: ["\(self.home)/Documents/a.txt"],
            flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)], lastEventID: 43
        )
        #expect(lost.lost)
        let done = filter.batch(paths: [""], flags: [FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)],
                                lastEventID: 44)
        #expect(done.historyDone)
        #expect(done.paths.isEmpty)
    }

    @Test func homeIsWatchedThroughItsVisibleFoldersAndCloudRootsGetTheirOwn() {
        let cloud = "\(self.home)/Library/CloudStorage/Drive"
        let plans = FileIndexService.streamPlans(
            roots: [self.home, cloud, "/fixture/external"], home: self.home,
            homeChildren: ["\(self.home)/Documents", "\(self.home)/Desktop", "\(self.home)/Movies"],
            excluded: ["\(self.home)/Documents/Skipped", "/elsewhere/unrelated", "\(self.home)/Movies"]
        )
        #expect(plans == [
            .init(paths: ["\(self.home)/Documents", "\(self.home)/Desktop"],
                  exclusions: ["\(self.home)/Documents/Skipped"], roots: [self.home], watchesHomeChildren: true),
            .init(paths: ["/fixture/external"], exclusions: [], roots: ["/fixture/external"]),
            .init(paths: [cloud], exclusions: [], roots: [cloud]),
        ])
        // Home itself, `~/Library` and the dot-directories never reach
        // FSEvents, so no exclusion slot is spent holding them back.
        let watched = plans.flatMap(\.paths)
        #expect(!watched.contains(self.home))
        #expect(!watched.contains { $0.hasPrefix(self.home + "/.") })
        #expect(!plans.flatMap(\.exclusions).contains { $0.hasPrefix(self.home + "/Library") })
    }

    @Test func rootsInsideHomeFoldersRideAlongOnTheHomeStream() {
        let plans = FileIndexService.streamPlans(
            roots: [self.home, "\(self.home)/Documents", "\(self.home)/Documents/Project", "\(self.home)/.config"],
            home: self.home, homeChildren: ["\(self.home)/Documents", "\(self.home)/Pictures"], excluded: []
        )
        #expect(plans == [
            .init(paths: ["\(self.home)/Documents", "\(self.home)/Pictures"], exclusions: [],
                  roots: [self.home, "\(self.home)/Documents", "\(self.home)/Documents/Project"],
                  watchesHomeChildren: true),
            .init(paths: ["\(self.home)/.config"], exclusions: [], roots: ["\(self.home)/.config"]),
        ])
    }

    @Test func visibleHomeDirectoriesSkipEverythingTheScannerSkips() throws {
        let fake = FileMetadataScanner.canonicalURL(
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        )
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fake) }
        for name in ["Documents", "Music", "Library", ".cache", "Skipped", "node_modules", "Flagged"] {
            try FileManager.default.createDirectory(
                at: fake.appendingPathComponent(name, isDirectory: true), withIntermediateDirectories: true
            )
        }
        var flagged = fake.appendingPathComponent("Flagged", isDirectory: true)
        var values = URLResourceValues()
        values.isHidden = true
        try flagged.setResourceValues(values)
        try FileManager.default.createSymbolicLink(
            at: fake.appendingPathComponent("Linked"), withDestinationURL: fake.appendingPathComponent("Documents")
        )
        try Data().write(to: fake.appendingPathComponent("notes.txt"))
        let policy = FileIndexPathPolicy(roots: [fake], exclusions: ["node_modules", fake.path + "/Skipped"])
        #expect(FileIndexService.visibleHomeDirectories(in: fake.path, policy: policy) == [
            fake.path + "/Documents", fake.path + "/Music",
        ])
    }

    @Test func eventsInsidePackagesCollapseOntoThePackage() {
        let filter = FileIndexEventFilter(policy: self.policy())
        let library = "\(self.home)/Pictures/Photos Library.photoslibrary"
        let batch = filter.batch(
            paths: [
                "\(library)/database/Photos.sqlite-wal",
                "\(self.home)/Applications/Tool.app/Contents/Info.plist",
                library,
                "\(self.home)/Documents/notes.v2/a.txt",
            ],
            flags: [self.modified, self.modified, self.modified, self.modified],
            lastEventID: 9
        )
        #expect(batch.paths == [
            library, "\(self.home)/Applications/Tool.app", library, "\(self.home)/Documents/notes.v2/a.txt",
        ])
        #expect(batch.flags == [0, 0, self.modified, self.modified])
    }

    @Test func exclusionsNeverSwallowARootAndAreCappedAtEight() {
        let plans = FileIndexService.streamPlans(
            roots: ["/fixture/a"], home: self.home,
            excluded: ["/fixture/a"] + (0 ..< 12).map { "/fixture/a/skip\($0)" }
        )
        #expect(plans.count == 1)
        #expect(plans[0].exclusions.count == 8)
        #expect(!plans[0].exclusions.contains("/fixture/a"))
    }
}
