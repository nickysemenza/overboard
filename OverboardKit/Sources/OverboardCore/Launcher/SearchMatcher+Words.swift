import Foundation

public extension SearchMatcher {
    /// Words as a reader sees them: `tokens`' letter/digit runs, also split
    /// at CamelCase and acronym boundaries, then folded like `AppMatcher.fold`.
    /// "DrawerViewModel" → drawer, view, model; "URLSession" → url, session;
    /// "file2Name" → file2, name. A one-letter lowercase lead ("iPhone"), a
    /// leading number ("1Password") and a plural acronym ("PDFs") stay whole.
    static func words(in text: String) -> [String] {
        let characters = Array(text)
        var joined = ""
        var word: [Character] = []
        for (index, character) in characters.enumerated() {
            guard character.isLetter || character.isNumber else {
                Self.flush(&word, into: &joined)
                continue
            }
            if Self.startsWord(at: index, in: characters, after: word) {
                Self.flush(&word, into: &joined)
            }
            word.append(character)
        }
        Self.flush(&word, into: &joined)
        // One fold for the whole text: folding never introduces a space, and
        // can change a word's length ("ß" → "ss"), so words fold after splitting.
        return AppMatcher.fold(joined).split(separator: " ").map(String.init)
    }

    private static func startsWord(at index: Int, in characters: [Character], after word: [Character]) -> Bool {
        guard let previous = word.last else { return false }
        let character = characters[index]
        guard character.isUppercase else { return false }
        if previous.isLowercase {
            return word.count > 1
        }
        if previous.isNumber {
            return word.contains(where: \.isLetter)
        }
        // The last capital of an acronym starts the next word: URL|Session.
        return previous.isUppercase && index + 2 < characters.count
            && characters[index + 1].isLowercase && characters[index + 2].isLowercase
    }

    private static func flush(_ word: inout [Character], into joined: inout String) {
        guard !word.isEmpty else { return }
        if !joined.isEmpty {
            joined.append(" ")
        }
        joined.append(contentsOf: word)
        word.removeAll(keepingCapacity: true)
    }
}
