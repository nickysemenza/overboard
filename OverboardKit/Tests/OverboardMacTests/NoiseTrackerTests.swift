import Darwin
import Foundation
import OverboardCore
@testable import OverboardMac
import Testing

struct NoiseTrackerTests {
    /// Relative paths in the fixture; a trailing slash marks a directory.
    private static let fixture = [
        ".gitignore": "*.log\n/top-only/\n",
        "a/.gitignore": "gen/\n/anchored\n",
        "a/b/.gitignore": "secret.txt\n",
        "Caf\u{E9}/.gitignore": "brouillon/\n",
        "Re\u{301}sume\u{301}/.gitignore": "/draft\n",
    ]

    private static let files = [
        "notes.md", "x.log", "top-only/kept.txt", "a/top-only/kept.txt",
        "a/secret.txt", "a/b/secret.txt", "a/b/c/d/file.txt", "a/b/c/d/deep.log",
        "a/gen/out.txt", "a/b/gen", "a/b/c/gen/x.txt", "a/anchored/x.txt", "a/b/anchored/x.txt",
        "pkg/lib@v1.2.3/src/main.go", "pkg/lib/src/main.go", "Downloads/app-1.2.3.dmg",
        "Caf\u{E9}/brouillon/x.txt", "Caf\u{E9}/final/x.txt", "Caf\u{E9}/\u{E9}t\u{E9}@v2.0/x.txt",
        "Re\u{301}sume\u{301}/draft/x.txt", "Re\u{301}sume\u{301}/sub/draft/x.txt",
        "\u{1F4C1} Emoji/x.log", "\u{1F4C1} Emoji/plain.txt",
    ]

    private static let expectedNoise: Set = [
        "x.log", "top-only", "top-only/kept.txt", "a/b/secret.txt", "a/b/c/d/deep.log",
        "a/gen", "a/gen/out.txt", "a/b/c/gen", "a/b/c/gen/x.txt", "a/anchored", "a/anchored/x.txt",
        "pkg/lib@v1.2.3", "pkg/lib@v1.2.3/src", "pkg/lib@v1.2.3/src/main.go",
        "Caf\u{E9}/brouillon", "Caf\u{E9}/brouillon/x.txt", "Caf\u{E9}/\u{E9}t\u{E9}@v2.0",
        "Caf\u{E9}/\u{E9}t\u{E9}@v2.0/x.txt",
        "Re\u{301}sume\u{301}/draft", "Re\u{301}sume\u{301}/draft/x.txt", "\u{1F4C1} Emoji/x.log",
    ]

    private struct Entry {
        let path: String
        let relative: String
        let isDirectory: Bool
    }

    /// Builds the fixture and returns its canonical root plus every entry the
    /// scanner would visit, parents before children, as root-joined paths.
    private func makeTree() throws -> (root: String, entries: [Entry]) {
        let root = FileMetadataScanner.canonicalURL(
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        for file in Self.files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        for (file, contents) in Self.fixture {
            try Data(contents.utf8).write(to: root.appendingPathComponent(file))
        }
        var entries: [Entry] = []
        func walk(_ directory: String, _ relative: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
                where !name.hasPrefix(".")
            {
                let path = directory + "/" + name, child = relative.isEmpty ? name : relative + "/" + name
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
                entries.append(Entry(path: path, relative: child, isDirectory: isDirectory.boolValue))
                if isDirectory.boolValue {
                    try walk(path, child)
                }
            }
        }
        try walk(root.path, "")
        return (root.path, entries)
    }

    @Test func classifiesNestedGitignoresStampsAndInheritance() throws {
        let (root, entries) = try self.makeTree()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let tracker = NoiseTracker(root: root)
        let noisy = Set(entries.filter { tracker.isNoise(path: $0.path, isDirectory: $0.isDirectory) }
            .map(\.relative.precomposedStringWithCanonicalMapping))
        #expect(noisy == Set(Self.expectedNoise.map(\.precomposedStringWithCanonicalMapping)))
    }

    @Test func agreesWithTheAncestorWalkInAnyVisitOrder() throws {
        let (root, entries) = try self.makeTree()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let legacy = LegacyNoiseTracker(root: root)
        let expected = entries.map { legacy.isNoise(path: $0.path, isDirectory: $0.isDirectory) }
        for order in [entries, entries.reversed()] {
            let tracker = NoiseTracker(root: root)
            let actual = Dictionary(uniqueKeysWithValues: order.map {
                ($0.path, tracker.isNoise(path: $0.path, isDirectory: $0.isDirectory))
            })
            for (entry, noise) in zip(entries, expected) {
                #expect(actual[entry.path] == noise, "\(entry.relative)")
            }
        }
        // Repeat questions hit the cache and keep their answers.
        let tracker = NoiseTracker(root: root)
        for entry in entries + entries {
            #expect(tracker.isNoise(path: entry.path, isDirectory: entry.isDirectory)
                == legacy.isNoise(path: entry.path, isDirectory: entry.isDirectory), "\(entry.relative)")
        }
    }

    @Test func theRootAndPathsOutsideItOnlyConsultTheirOwnName() {
        let tracker = NoiseTracker(root: "/fixture/tool-1.2.0")
        #expect(tracker.isNoise(path: "/fixture/tool-1.2.0", isDirectory: true))
        #expect(!tracker.isNoise(path: "/fixture/tool-1.2.0", isDirectory: false))
        #expect(!tracker.isNoise(path: "/fixture/tool-1.2.0/src", isDirectory: true))
        #expect(tracker.isNoise(path: "/elsewhere/lib@v1.0", isDirectory: true))
        #expect(!tracker.isNoise(path: "/fixture/tool-1.2.0x/lib", isDirectory: true))
    }
}

/// The ancestor-walking implementation this tracker replaced, kept verbatim
/// as the reference for its semantics.
private final class LegacyNoiseTracker {
    private let root: String
    private var folders: [String: Bool] = [:]
    private var rules: [String: GitIgnoreRules?] = [:]

    init(root: String) {
        self.root = root
    }

    func isNoise(path: String, isDirectory: Bool) -> Bool {
        if isDirectory, let cached = self.folders[path] {
            return cached
        }
        let parent = (path as NSString).deletingLastPathComponent
        let noisy = self.folderIsNoise(parent)
            || (isDirectory && NoiseClassifier.isVersionStamped(folderName: (path as NSString).lastPathComponent))
            || self.ignoredByGitignore(path, isDirectory: isDirectory)
        if isDirectory {
            self.folders[path] = noisy
        }
        return noisy
    }

    private func folderIsNoise(_ folder: String) -> Bool {
        guard folder != self.root, folder.hasPrefix(self.root + "/") else { return false }
        return self.isNoise(path: folder, isDirectory: true)
    }

    private func ignoredByGitignore(_ path: String, isDirectory: Bool) -> Bool {
        var folder = (path as NSString).deletingLastPathComponent
        while folder == self.root || folder.hasPrefix(self.root + "/") {
            if let rules = self.rules(in: folder),
               rules.ignores(relativePath: String(path.dropFirst(folder.count + 1)), isDirectory: isDirectory)
            {
                return true
            }
            guard folder != self.root else { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    private func rules(in folder: String) -> GitIgnoreRules? {
        if let cached = self.rules[folder] {
            return cached
        }
        let loaded = (try? String(contentsOfFile: folder + "/.gitignore", encoding: .utf8))
            .map(GitIgnoreRules.init).flatMap { $0.isEmpty ? nil : $0 }
        self.rules[folder] = .some(loaded)
        return loaded
    }
}
