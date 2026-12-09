import Foundation
@testable import OverboardMac
import Testing

struct FileIndexPathPolicyTests {
    private let home = FileMetadataScanner.canonicalURL(FileManager.default.homeDirectoryForCurrentUser).path

    private func policy(exclusions: [String]? = nil) -> FileIndexPathPolicy {
        FileIndexPathPolicy(
            roots: [
                URL(fileURLWithPath: self.home, isDirectory: true),
                URL(fileURLWithPath: self.home + "/Library/CloudStorage/Drive", isDirectory: true),
                URL(fileURLWithPath: self.home + "/Documents/Nested", isDirectory: true),
                URL(fileURLWithPath: "/fixture/external", isDirectory: true),
                URL(fileURLWithPath: "/fixture/external/inner/deeper", isDirectory: true),
            ],
            exclusions: exclusions ?? [
                "node_modules", "Caf\u{E9}", self.home + "/Documents/Skipped", "/fixture/external/inner/skip",
            ]
        )
    }

    private var directories: [String] {
        [
            self.home, self.home + "/Documents", self.home + "/Documents/proj", self.home + "/LibraryNotes",
            self.home + "/Documents/Nested", self.home + "/Documents/Nested/sub",
            self.home + "/Library/CloudStorage/Drive", self.home + "/Library/CloudStorage/Drive/Docs",
            "/fixture/external", "/fixture/external/inner", "/fixture/external/inner/deeper",
            "/fixture/external/inner/deeper/x",
        ]
    }

    private let names = [
        "report.pdf", "Library", "LibraryNotes", ".git", ".zshrc", "node_modules", "node_modules2", "Caf\u{E9}",
        "Skipped", "Skipped2", "Nested", "Nest", "Drive", "inner", "deeper", "skip", "skipper",
        "Documents", "\u{1F4C1} Emoji", "r\u{E9}sum\u{E9}.pdf", "Library.pdf",
    ]

    @Test func childCheckAgreesWithFullOwnership() {
        for policy in [self.policy(), self.policy(exclusions: [])] {
            for directory in self.directories {
                guard let owner = policy.owner(ofPath: directory)?.path else { continue }
                for name in self.names {
                    let path = FileMetadataScanner.join(directory, name)
                    let expected = policy.owner(ofPath: path)?.path == owner
                    #expect(policy.ownsChild(name: name, path: path, inDirectory: directory, ownedBy: owner)
                        == expected, "\(path) under \(owner)")
                }
            }
        }
    }

    @Test func childCheckRejectsEachExclusionKind() {
        let policy = self.policy()
        let home = self.home
        func owns(_ name: String, in directory: String, root: String) -> Bool {
            policy.ownsChild(name: name, path: FileMetadataScanner.join(directory, name), inDirectory: directory,
                             ownedBy: root)
        }
        #expect(!owns("Library", in: home, root: home))
        #expect(owns("Library", in: home + "/Documents", root: home))
        #expect(!owns(".hidden", in: home + "/Documents", root: home))
        #expect(!owns("node_modules", in: home + "/Documents/proj", root: home))
        #expect(!owns("Skipped", in: home + "/Documents", root: home))
        #expect(owns("Skipped2", in: home + "/Documents", root: home))
        // A nested root claims its own folder away from the outer root.
        #expect(!owns("Nested", in: home + "/Documents", root: home))
        #expect(!owns("deeper", in: "/fixture/external/inner", root: "/fixture/external"))
        #expect(!owns("skip", in: "/fixture/external/inner", root: "/fixture/external"))
        #expect(owns("skipper", in: "/fixture/external/inner", root: "/fixture/external"))
    }

    @Test func libraryIsOnlyExcludedDirectlyUnderAHomeRoot() {
        let parent = (self.home as NSString).deletingLastPathComponent
        let policy = FileIndexPathPolicy(roots: [URL(fileURLWithPath: parent, isDirectory: true)], exclusions: [])
        // A root above home keeps ~/Library, exactly as `owner(ofPath:)` does.
        let path = self.home + "/Library"
        #expect(policy.owner(ofPath: path)?.path == parent)
        #expect(policy.ownsChild(name: "Library", path: path, inDirectory: self.home, ownedBy: parent))
    }
}
