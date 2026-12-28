import Foundation
@testable import OverboardCore
import Testing

struct SeenPathSetTests {
    @Test func storesFindsDuplicatesAndUnicodePathsInBinaryOrder() {
        let seen = SeenPathSet()
        #expect(seen.isEmpty)
        #expect(!seen.contains("/fixture/missing.txt"))

        let paths = [
            "/fixture/zeta.txt",
            "/fixture/Café résumé.pdf",
            "/fixture/alpha/file.txt",
            "/fixture/alpha",
            "/fixture/alpha0",
            "/fixture/folder 👩‍💻/notes.md",
            "/fixture/alpha/file.txt",
            "",
        ]
        for path in paths {
            seen.insert(path)
        }
        seen.prepareForLookup()

        #expect(seen.count == paths.count)
        for path in paths {
            #expect(seen.contains(path))
        }
        #expect(!seen.contains("/fixture/alph"))
        #expect(!seen.contains("/fixture/alpha/"))
        #expect(!seen.contains("/fixture/alpha1"))
        #expect(!seen.contains("/fixture/Café"))
    }

    @Test func growsBeyondInitialCapacityAndReleasesCleanly() {
        let seen = SeenPathSet()
        let total = 5000
        for index in stride(from: total - 1, through: 0, by: -1) {
            seen.insert("/Users/test/Documents/project-\(index % 40)/component-file-\(index).swift")
        }
        seen.prepareForLookup()
        #expect(seen.count == total)
        for index in [0, 1, 512, 1024, 2499, 4999] {
            #expect(seen.contains("/Users/test/Documents/project-\(index % 40)/component-file-\(index).swift"))
        }
        #expect(!seen.contains("/Users/test/Documents/project-0/component-file-5000.swift"))

        seen.release()
        #expect(seen.isEmpty)
        #expect(!seen.contains("/Users/test/Documents/project-0/component-file-0.swift"))
    }
}
