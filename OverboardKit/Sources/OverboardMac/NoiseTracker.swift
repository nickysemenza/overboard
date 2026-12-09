import Darwin
import Foundation
import OverboardCore

/// Index-time noise detection for one scan: a folder is a noise location
/// when its name carries a version stamp or a `.gitignore` above it ignores
/// it, and everything inside a noise location is noise too. Results are
/// cached per folder, so each folder's name and `.gitignore` are examined
/// once per scan however many files it holds.
///
/// `.gitignore` is the one file whose contents indexing reads, and only when
/// it is already on disk: a dataless cloud placeholder is never downloaded.
///
/// Runs on every indexed path, so it works on UTF-8 bytes throughout: no
/// `NSString` path methods (their bridged UTF-16 results compare against
/// native strings through Unicode normalization) and no plain `String` keys
/// (which hash non-ASCII text through normalization too).
final nonisolated class NoiseTracker {
    /// One `.gitignore` in effect below a folder: its rules, and the UTF-8
    /// length of that folder's path plus its slash, so a descendant's path
    /// relative to it is a byte slice.
    private struct Gitignore {
        let prefixCount: Int
        let rules: GitIgnoreRules
    }

    /// What a folder hands its contents: whether it is a noise location, and
    /// every `.gitignore` from it up to the root (inherited from the parent,
    /// so checking a file is one lookup with no ancestor walk). A noise
    /// folder's contents are noise whatever their rules say, so it keeps none.
    private struct Folder {
        let isNoise: Bool
        let gitignores: [Gitignore]
    }

    /// A path compared and hashed by its exact UTF-8 bytes. Scan paths are
    /// the root plus names the kernel returned, so byte identity is the
    /// identity that matters, and it hashes in one pass.
    private struct PathKey: Hashable {
        let path: String

        static func == (lhs: PathKey, rhs: PathKey) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }

        func hash(into hasher: inout Hasher) {
            let hashed: Void? = self.path.utf8.withContiguousStorageIfAvailable {
                hasher.combine(bytes: UnsafeRawBufferPointer($0))
            }
            if hashed == nil {
                for byte in self.path.utf8 {
                    hasher.combine(byte)
                }
            }
        }
    }

    private let root: PathKey
    /// `root + "/"`, or just `/` for the filesystem root.
    private let rootPrefix: String
    private var folders: [PathKey: Folder] = [:]

    init(root: String) {
        self.root = PathKey(path: root)
        self.rootPrefix = root == "/" ? root : root + "/"
    }

    func isNoise(path: String, isDirectory: Bool) -> Bool {
        let bytes = path.utf8
        guard bytes.count > self.rootPrefix.utf8.count, bytes.starts(with: self.rootPrefix.utf8) else {
            // The root itself, or a path outside it: no folder or
            // `.gitignore` above it belongs to this scan.
            return isDirectory && NoiseClassifier.isVersionStamped(folderName: NoiseClassifier.lastPathComponent(path))
        }
        if isDirectory {
            return self.folder(PathKey(path: path)).isNoise
        }
        let parent = self.folder(Self.parent(of: path))
        return parent.isNoise || Self.ignored(path, by: parent.gitignores, isDirectory: false)
    }

    /// The record for `key`, which is the root or below it. Building one
    /// builds its ancestors' first, each once per scan.
    private func folder(_ key: PathKey) -> Folder {
        if let cached = self.folders[key] {
            return cached
        }
        let folder: Folder
        if key == self.root {
            let rules = Self.readGitignore(in: self.rootPrefix)
            folder = Folder(isNoise: false, gitignores: rules.map {
                [Gitignore(prefixCount: self.rootPrefix.utf8.count, rules: $0)]
            } ?? [])
        } else {
            let parent = self.folder(Self.parent(of: key.path))
            let isNoise = parent.isNoise
                || NoiseClassifier.isVersionStamped(folderName: Self.name(of: key.path))
                || Self.ignored(key.path, by: parent.gitignores, isDirectory: true)
            var gitignores = isNoise ? [] : parent.gitignores
            if !isNoise, let rules = Self.readGitignore(in: key.path + "/") {
                gitignores.append(Gitignore(prefixCount: key.path.utf8.count + 1, rules: rules))
            }
            folder = Folder(isNoise: isNoise, gitignores: gitignores)
        }
        self.folders[key] = folder
        return folder
    }

    /// Any `.gitignore` from the path's own folder up to the root, as git
    /// itself would consult them.
    private static func ignored(_ path: String, by gitignores: [Gitignore], isDirectory: Bool) -> Bool {
        gitignores.contains { gitignore in
            let relative = String(Substring(path.utf8.dropFirst(gitignore.prefixCount)))
            return gitignore.rules.ignores(relativePath: relative, isDirectory: isDirectory)
        }
    }

    /// The bytes before the final slash, or `/` for a top-level path. Only
    /// called on paths below the root, which always contain a slash.
    private static func parent(of path: String) -> PathKey {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: Self.slash), slash != bytes.startIndex else {
            return PathKey(path: "/")
        }
        return PathKey(path: String(Substring(bytes[..<slash])))
    }

    /// The bytes after the final slash.
    private static func name(of path: String) -> String {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: Self.slash) else { return path }
        return String(Substring(bytes[bytes.index(after: slash)...]))
    }

    private static let slash = UInt8(ascii: "/")

    /// `folder` ends in a slash.
    private static func readGitignore(in folder: String) -> GitIgnoreRules? {
        let path = folder + ".gitignore"
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size <= 64 * 1024,
              let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8)
        else { return nil }
        let rules = GitIgnoreRules(text)
        return rules.isEmpty ? nil : rules
    }
}
