//
//  InstructionSpellFixer.swift
//  SoSimple
//
//  Fixes typos in an AI bar instruction on-device before it is parsed or sent to the
//  model. Words are first matched against the user's own note titles ("egs" → "Eggs"),
//  then against the macOS spell checker ("buter" → "butter"). The small local model
//  without thinking otherwise latches onto the wrong note or copies typos into titles.
//

import AppKit
import Foundation

@MainActor
enum InstructionSpellFixer {
    /// Returns the instruction with misspelled words replaced. Words that are correct,
    /// that appear in the user's notes, or that look like names are left alone.
    static func correct(_ instruction: String, vocabulary: Set<String>) -> String {
        let pattern = try? NSRegularExpression(pattern: "[\\p{L}']+")
        let nsText = instruction as NSString
        guard let matches = pattern?.matches(in: instruction, range: NSRange(location: 0, length: nsText.length)),
              !matches.isEmpty else { return instruction }

        var result = instruction as NSString
        // Replace from the end so earlier ranges stay valid.
        for match in matches.reversed() {
            let word = nsText.substring(with: match.range)
            guard let replacement = correction(for: word, isFirstWord: match.range.location == firstLetterIndex(in: nsText), vocabulary: vocabulary),
                  replacement != word else { continue }
            result = result.replacingCharacters(in: match.range, with: replacement) as NSString
        }
        return result as String
    }

    /// Lowercased words used in note titles, to correct towards and to protect.
    static func vocabulary(from titles: [String]) -> Set<String> {
        var words = Set<String>()
        for title in titles {
            for word in NoteNavigator.normalize(title).split(separator: " ") where word.count >= 2 {
                words.insert(String(word))
            }
        }
        return words
    }

    /// The user's first preferred language the spell checker supports. Automatic language
    /// detection is unreliable on single words ("delte" is valid Danish), so pin it.
    private static let spellingLanguage: String = {
        let available = NSSpellChecker.shared.availableLanguages
        for preferred in Locale.preferredLanguages {
            if available.contains(preferred) { return preferred }
            let base = String(preferred.prefix(while: { $0 != "-" && $0 != "_" }))
            if available.contains(base) { return base }
            if let match = available.first(where: { $0.hasPrefix(base) }) { return match }
        }
        return available.contains("en") ? "en" : NSSpellChecker.shared.language()
    }()

    private static func firstLetterIndex(in text: NSString) -> Int {
        let range = text.rangeOfCharacter(from: .letters)
        return range.location
    }

    private static func correction(for word: String, isFirstWord: Bool, vocabulary: Set<String>) -> String? {
        let lower = word.lowercased()
        guard lower.count >= 3, !lower.contains("'") else { return nil }
        if vocabulary.contains(lower) { return nil }

        // Real dictionary words are never changed ("milk" stays "milk" even if a note says "mild").
        let checker = NSSpellChecker.shared
        let language = spellingLanguage
        let misspelled = checker.checkSpelling(
            of: lower, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
        )
        guard misspelled.location != NSNotFound else { return nil }

        // Command words first: "delte" means "delete", not the dictionary's "delta".
        if isFirstWord || lower.count >= 4, let command = closestWord(to: lower, in: commandWords) {
            return matchCase(command, like: word)
        }

        // A close match in the user's own notes is the most likely intent ("egs" → "eggs").
        if let noteWord = closestNoteWord(to: lower, in: vocabulary) {
            return matchCase(noteWord, like: word)
        }

        // Leave probable names alone ("Qwen", "Figma"): capitalised words that aren't the
        // first word of the sentence.
        if !isFirstWord, word.first?.isUppercase == true { return nil }

        guard let fixed = checker.correction(
            forWordRange: NSRange(location: 0, length: (lower as NSString).length),
            in: lower,
            language: language,
            inSpellDocumentWithTag: 0
        ) else { return nil }
        return matchCase(fixed, like: word)
    }

    /// Words people use to give the agent commands.
    private static let commandWords: Set<String> = [
        "add", "delete", "remove", "rename", "mark", "check", "uncheck", "complete", "sort", "move",
        "open", "show", "take", "navigate", "create", "make", "change", "edit", "update", "replace",
        "tag", "untag", "clear", "duplicate", "copy", "list", "plan", "suggest", "brainstorm", "group",
        "merge", "split", "alphabetically", "everything", "done", "undone", "finished", "unfinished",
        "first", "last", "below", "above", "under", "inside", "into", "subnote", "subnotes", "items"
    ]

    /// Command words only take one slip, so "moveis" isn't read as "move".
    private static func closestWord(to word: String, in words: Set<String>) -> String? {
        closestNoteWord(to: word, in: words, maxDistance: 1)
    }

    private static func closestNoteWord(to word: String, in vocabulary: Set<String>, maxDistance: Int? = nil) -> String? {
        let maxDistance = maxDistance ?? (word.count >= 6 ? 2 : 1)
        var best: (word: String, distance: Int)?
        for candidate in vocabulary where abs(candidate.count - word.count) <= maxDistance && candidate.count >= 3 {
            let distance = editDistance(word, candidate, limit: maxDistance)
            guard distance <= maxDistance else { continue }
            if best == nil || distance < best!.distance {
                best = (candidate, distance)
            }
        }
        return best?.word
    }

    private static func matchCase(_ replacement: String, like original: String) -> String {
        if original == original.uppercased(), original.count > 1 { return replacement.uppercased() }
        if original.first?.isUppercase == true { return replacement.prefix(1).uppercased() + replacement.dropFirst() }
        return replacement
    }

    /// Optimal string alignment distance (counts a swap of two letters as one edit, so
    /// "opne" → "open" is 1).
    nonisolated static func editDistance(_ a: String, _ b: String, limit: Int = .max) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            var rowMin = Int.max
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
                rowMin = min(rowMin, d[i][j])
            }
            if rowMin > limit { return rowMin }
        }
        return d[a.count][b.count]
    }
}
