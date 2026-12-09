import Foundation
@testable import OverboardCore
import Testing

struct NoiseClassifierTests {
    @Test func lastPathComponentMatchesNSString() {
        let samples = [
            "", "/", "//", "a", "a/", "a//", "/a", "/a/", "a/b", "a/b/", "/a/b/c.txt", "vendor/mailer/notes",
            "Caf\u{E9}/r\u{E9}sum\u{E9}.pdf", "Cafe\u{301}/re\u{301}sume\u{301}", "\u{1F600}/\u{1F4C1} x", "./.git",
        ]
        for sample in samples {
            #expect(NoiseClassifier.lastPathComponent(sample) == (sample as NSString).lastPathComponent, "\(sample)")
        }
    }

    @Test func versionStampPrefilterKeepsTheRegexAnswer() {
        let names = [
            "alpha@v1.2.3", "lib-4.17.21", "x@1.2", "x-v1.2", "x-\u{0661}.\u{0662}", "x@v1.", "x@v.1.2", "x-1",
            "1.2.3", "@", "-.", "plain", "Caf\u{E9}-2.0", "draft2020-12", "a.b-c", "v1.2-beta",
        ]
        for name in names {
            #expect(
                NoiseClassifier.isVersionStamped(folderName: name) == name.contains(/[@-]v?\d+(\.\d+)+/),
                "\(name)"
            )
        }
    }

    @Test func gitignoreUnanchoredPatternsMatchTheFinalNameOnly() {
        let rules = GitIgnoreRules("build\n*.log\nout/\nCaf\u{E9}\n")
        #expect(rules.ignores(relativePath: "build", isDirectory: false))
        #expect(rules.ignores(relativePath: "a/b/build", isDirectory: true))
        #expect(!rules.ignores(relativePath: "build/src", isDirectory: true))
        #expect(rules.ignores(relativePath: "deep/nested/x.log", isDirectory: false))
        #expect(rules.ignores(relativePath: "x/out", isDirectory: true))
        #expect(!rules.ignores(relativePath: "x/out", isDirectory: false))
        #expect(rules.ignores(relativePath: "docs/Caf\u{E9}", isDirectory: true))
    }
}
