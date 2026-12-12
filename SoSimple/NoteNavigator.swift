//
//  NoteNavigator.swift
//  SoSimple
//
//  Fast, local "open X" handling for the AI bar. Navigation requests are recognised
//  with simple phrase rules and resolved against the outline's cached note index with
//  fuzzy title matching, so they take milliseconds and never depend on the language
//  model guessing a ref. Only edits go to the model.
//

import Foundation

/// A navigation request parsed from an instruction: where to go and what to do after.
struct NoteNavigationIntent: Equatable {
    /// Candidate target phrases, best guess first. "open groceries and add apples" yields
    /// "groceries and add apples" and "groceries" (with "add apples" left to do there).
    var targets: [(phrase: String, then: String?)]
    /// The command word was only a near match ("opne"), so it should navigate only when a
    /// note matches clearly; otherwise the request goes to the model as usual.
    var verbWasFuzzy = false

    static func == (lhs: NoteNavigationIntent, rhs: NoteNavigationIntent) -> Bool {
        lhs.targets.map(\.phrase) == rhs.targets.map(\.phrase)
            && lhs.targets.map(\.then) == rhs.targets.map(\.then)
    }

    private static let leadingFillers = [
        "um", "uh", "er", "hmm", "ok", "okay", "so", "hey", "please", "now",
        "can you", "could you", "would you", "will you", "i want to", "i'd like to", "let's", "lets"
    ]

    /// Longest first so "go back to" wins over "go to".
    private static let verbs = [
        "take me back to", "bring me back to", "go back up to", "navigate to", "take me to",
        "bring me to", "go back to", "go up to", "go into", "go to", "go too", "go two", "zoom in on", "zoom into",
        "zoom in to", "jump back to", "jump to", "switch to", "get me to", "pull up", "bring up",
        "open up", "show me", "open", "show", "find", "visit", "enter"
    ]

    /// Removes a leading navigation verb, tolerating typos ("opne", "tkae me to", "goto").
    /// Returns nil when the text doesn't start with one.
    private static func stripVerb(from text: String) -> (rest: String, fuzzy: Bool)? {
        if let verb = verbs.first(where: { text.hasPrefix($0 + " ") }) {
            let rest = String(text.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : (rest, false)
        }

        let words = text.split(separator: " ").map(String.init)
        for verb in verbs {
            // Short or common verbs collide with ordinary words ("fine", "kind", "inter").
            guard !["find", "visit", "enter"].contains(verb) else { continue }
            let verbWords = verb.split(separator: " ").map(String.init)
            guard words.count > verbWords.count else { continue }
            let typed = Array(words.prefix(verbWords.count))
            let matches = zip(typed, verbWords).allSatisfy { typedWord, verbWord in
                if typedWord == verbWord { return true }
                // Short words like "to" and "me" must be exact; longer ones allow one slip.
                guard verbWord.count >= 4 || (verbWord.count == 3 && typedWord.count >= 3) else { return false }
                return InstructionSpellFixer.editDistance(typedWord, verbWord, limit: 1) <= 1
            }
            if matches {
                return (words.dropFirst(verbWords.count).joined(separator: " "), true)
            }
        }

        // "goto groceries", "goback to groceries"
        if words.count > 1, ["goto", "gotto"].contains(words[0]) {
            return (words.dropFirst().joined(separator: " "), false)
        }
        return nil
    }

    private static let separators = [", and then ", " and then ", ", then ", " then ", " and ", ", "]

    static func parse(_ instruction: String) -> NoteNavigationIntent? {
        let text = stripFillers(from: instruction)
        guard let (rest, verbWasFuzzy) = stripVerb(from: text) else { return nil }

        var targets: [(phrase: String, then: String?)] = [(cleanTarget(rest), nil)]
        // "the groceries list" may mean the note "Groceries".
        let withoutGenericTail = cleanTarget(rest, dropGenericTail: true)
        if withoutGenericTail != targets[0].phrase, !withoutGenericTail.isEmpty {
            targets.append((withoutGenericTail, nil))
        }
        for separator in separators {
            var searchStart = rest.startIndex
            while let range = rest.range(of: separator, range: searchStart..<rest.endIndex) {
                let head = cleanTarget(String(rest[..<range.lowerBound]))
                let tail = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty, !tail.isEmpty, !targets.contains(where: { $0.phrase == head }) {
                    targets.append((head, tail))
                }
                searchStart = range.upperBound
            }
        }
        return NoteNavigationIntent(targets: targets.filter { !$0.phrase.isEmpty }, verbWasFuzzy: verbWasFuzzy)
    }

    /// Lowercases and removes leading fillers ("um", "can you", "please").
    private static func stripFillers(from instruction: String) -> String {
        var text = instruction
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        var strippedFiller = true
        while strippedFiller {
            strippedFiller = false
            for filler in leadingFillers where text.hasPrefix(filler + " ") || text.hasPrefix(filler + ", ") {
                text = String(text.dropFirst(filler.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
                strippedFiller = true
            }
        }
        return text
    }

    private static let addVerbs = ["write down", "jot down", "note down", "add", "put", "append", "insert", "save"]
    private static let placeSeparators = [" to ", " into ", " under ", " onto ", " in ", " on "]
    private static let verbsTakingPlace: Set<String> = [
        "go", "talk", "walk", "drive", "send", "reply", "write", "listen", "move", "get", "come", "travel",
        "fly", "return", "switch", "respond", "email", "text", "call", "speak", "say", "explain", "show",
        "give", "bring", "take", "mail", "pay", "submit", "upload", "post", "ship", "deliver", "invite",
        "sign", "log", "check", "look", "drop", "head", "run", "pick", "hand", "tell", "introduce", "add"
    ]
    /// Places that mean "the note I'm on", which the model already handles.
    private static let selfPlaces: Set<String> = [
        "note", "page", "list", "here", "it", "this", "current", "current note", "this one", "end", "top", "bottom"
    ]

    /// Readings of "add <item> to <note>", latest separator first: "add talk to mom to
    /// pile todos" tries "pile todos" before "mom to pile todos". Empty when the request
    /// isn't an add or names no place.
    static func parsePlacements(_ instruction: String) -> [NotePlacementIntent] {
        let text = stripFillers(from: instruction)
        guard let verb = addVerbs.first(where: { text.hasPrefix($0 + " ") }) else { return [] }
        let rest = String(text.dropFirst(verb.count + 1))

        var splits: [(item: String, place: String, at: String.Index)] = []
        for separator in placeSeparators {
            var searchStart = rest.startIndex
            while let range = rest.range(of: separator, range: searchStart..<rest.endIndex) {
                let item = rest[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let place = String(rest[range.upperBound...])
                // "add go to the gym", "add talk to mom": the "to" belongs to the task.
                let lastWord = item.split(separator: " ").last.map(String.init) ?? ""
                if !item.isEmpty, !Self.verbsTakingPlace.contains(lastWord) {
                    splits.append((item, place, range.lowerBound))
                }
                searchStart = range.upperBound
            }
        }
        return splits.sorted { $0.at > $1.at }.compactMap { split in
            let place = cleanTarget(split.place)
            let shortPlace = cleanTarget(split.place, dropGenericTail: true)
            guard !place.isEmpty, !selfPlaces.contains(place), !selfPlaces.contains(shortPlace) else { return nil }
            var targets: [(phrase: String, then: String?)] = [(place, nil)]
            if shortPlace != place, !shortPlace.isEmpty { targets.append((shortPlace, nil)) }
            return NotePlacementIntent(item: split.item, place: NoteNavigationIntent(targets: targets))
        }
    }

    private static func cleanTarget(_ phrase: String, dropGenericTail: Bool = false) -> String {
        var words = phrase.split(separator: " ").map(String.init)
        while let first = words.first, ["the", "my", "a", "an", "our", "that", "this"].contains(first) {
            words.removeFirst()
        }
        while let last = words.last, ["note", "page", "folder", "please"].contains(last), words.count > 1 {
            words.removeLast()
        }
        if dropGenericTail {
            while let last = words.last, ["list", "lists", "notes", "section", "file", "one"].contains(last), words.count > 1 {
                words.removeLast()
            }
        }
        return words.joined(separator: " ")
    }
}

/// "add voice control to pile todos": what to add, and the note to add it to.
struct NotePlacementIntent {
    let item: String
    let place: NoteNavigationIntent
}

struct NoteNavigationCandidate: Identifiable, Equatable {
    let id: UUID
    let title: String
    let path: [String]
    let score: Double
    /// How close the note is to where the user is: 0 inside the open note, 1 under its
    /// parent, 2 under its grandparent… `Int.max` when unrelated (or nothing is open).
    var proximity: Int = .max
}

enum NoteNavigationResult {
    case match(NoteNavigationCandidate, then: String?)
    case ambiguous([NoteNavigationCandidate], then: String?)
    case notFound(query: String, suggestions: [NoteNavigationCandidate])
}

@MainActor
enum NoteNavigator {
    static let matchThreshold = 0.62
    static let clearMargin = 0.08

    static func resolve(
        _ intent: NoteNavigationIntent,
        in store: OutlineStore,
        currentID: UUID?
    ) -> NoteNavigationResult {
        let entries = store.allNoteEntries()
        let nearby = nearbyIDs(of: currentID, in: store)
        let proximity = proximityLevels(of: currentID, in: store)

        // Score every reading of the request ("groceries and add apples" as one title, or
        // "groceries" then "add apples") and keep the one whose best note matches best.
        // The full phrase comes first and wins ties.
        var bestAttempt: (ranked: [NoteNavigationCandidate], then: String?)?
        for target in intent.targets {
            let ranked = rank(
                target.phrase, entries: entries, store: store, nearby: nearby,
                proximity: proximity, currentID: currentID
            )
            if (ranked.first?.score ?? 0) > (bestAttempt?.ranked.first?.score ?? -1) {
                bestAttempt = (ranked, target.then)
            }
        }

        if let bestAttempt, (bestAttempt.ranked.first?.score ?? 0) >= matchThreshold {
            return decide(bestAttempt.ranked, then: bestAttempt.then)
        }

        let suggestions = Array((bestAttempt?.ranked ?? []).prefix(4).filter { $0.score >= 0.5 })
        return .notFound(query: intent.targets.first?.phrase ?? "", suggestions: suggestions)
    }

    private static func decide(_ ranked: [NoteNavigationCandidate], then: String?) -> NoteNavigationResult {
        guard let best = ranked.first else { return .notFound(query: "", suggestions: []) }
        // Consider every equally good match, not just the first few: with ten projects
        // that each have a "TODO", the one in the open project can rank anywhere.
        let close = ranked.filter { $0.score >= best.score - clearMargin && $0.score >= matchThreshold }
        if close.count <= 1 {
            return .match(best, then: then)
        }
        // When one of the equally good matches is clearly nearest to the open note
        // (inside it first, then under its parent, …) and, among those, the shallowest
        // ("Project › TODO" over "Project › tasks › TODO"), that's the one meant.
        func isNearer(_ a: NoteNavigationCandidate, _ b: NoteNavigationCandidate) -> Bool {
            if a.proximity != b.proximity { return a.proximity < b.proximity }
            if a.path.count != b.path.count { return a.path.count < b.path.count }
            return a.score > b.score
        }
        let byNearness = close.sorted(by: isNearer)
        let first = byNearness[0], second = byNearness[1]
        if first.proximity != .max,
           first.proximity < second.proximity
            || (first.proximity == second.proximity && first.path.count < second.path.count) {
            return .match(first, then: then)
        }
        return .ambiguous(Array(byNearness.prefix(5)), then: then)
    }

    // MARK: Ranking

    /// One way to read the request: the note's own title, plus optionally a parent
    /// ("leapstudio ideas" → title "ideas" somewhere under "leapstudio").
    private struct Reading {
        let title: String
        let titleTokens: [String]
        let scope: String?
        let scopeTokens: [String]
    }

    private static let scopeSeparators = [" inside ", " within ", " under ", " in ", " from ", " for ", " of ", " > ", " / ", " › "]

    private static func readings(for phrase: String) -> [Reading] {
        // "leapstudio's ideas" → "leapstudio ideas"
        let raw = phrase.lowercased()
            .replacingOccurrences(of: "'s ", with: " ")
            .replacingOccurrences(of: "’s ", with: " ")
        let query = normalize(raw)
        guard !query.isEmpty else { return [] }

        func reading(_ title: String, scope: String?) -> Reading? {
            let title = normalize(title)
            guard !title.isEmpty else { return nil }
            let scope = scope.map(normalize)
            if let scope, scope.isEmpty { return nil }
            return Reading(title: title, titleTokens: tokens(title), scope: scope, scopeTokens: scope.map(tokens) ?? [])
        }

        var result: [Reading] = []
        if let whole = reading(query, scope: nil) { result.append(whole) }

        // "ideas in leapstudio", "ideas under leapstudio", "leapstudio > ideas"
        for separator in scopeSeparators {
            if [" > ", " / ", " › "].contains(separator) {
                // "leapstudio > subnote > bugs": the last part is the note, the rest its path.
                guard let range = raw.range(of: separator, options: .backwards) else { continue }
                let scope = String(raw[..<range.lowerBound])
                    .replacingOccurrences(of: separator.trimmingCharacters(in: .whitespaces), with: " ")
                if let r = reading(String(raw[range.upperBound...]), scope: scope) { result.append(r) }
            } else if let range = raw.range(of: separator),
                      let r = reading(String(raw[..<range.lowerBound]), scope: String(raw[range.upperBound...])) {
                result.append(r)
            }
        }

        // "leapstudio ideas", "leap studio app ideas": leading words name a parent.
        let words = tokens(query)
        if words.count >= 2 {
            for split in 1..<words.count {
                let scope = words[..<split].joined(separator: " ")
                let title = words[split...].joined(separator: " ")
                if let r = reading(title, scope: scope) { result.append(r) }
            }
        }
        return result
    }

    private static func rank(
        _ phrase: String,
        entries: [OutlineSearchResult],
        store: OutlineStore,
        nearby: Set<UUID>,
        proximity: [UUID: Int],
        currentID: UUID?
    ) -> [NoteNavigationCandidate] {
        let readings = readings(for: phrase)
        guard !readings.isEmpty else { return [] }

        // Many notes share titles and parents, so cache normalisation and scores.
        var normalized: [String: String] = [:]
        func norm(_ text: String) -> String {
            if let cached = normalized[text] { return cached }
            let value = normalize(text)
            normalized[text] = value
            return value
        }
        var titleScores: [Int: [String: Double]] = [:]
        func titleScore(_ index: Int, _ title: String) -> Double {
            if let cached = titleScores[index]?[title] { return cached }
            let reading = readings[index]
            let value = similarity(query: reading.title, queryTokens: reading.titleTokens, title: title)
            titleScores[index, default: [:]][title] = value
            return value
        }
        var scopeScores: [Int: [String: Double]] = [:]
        func scopeScore(_ index: Int, _ ancestor: String) -> Double {
            if let cached = scopeScores[index]?[ancestor] { return cached }
            let reading = readings[index]
            let value = reading.scope.map {
                similarity(query: $0, queryTokens: reading.scopeTokens, title: ancestor)
            } ?? 0
            scopeScores[index, default: [:]][ancestor] = value
            return value
        }

        var scored: [NoteNavigationCandidate] = []
        scored.reserveCapacity(64)
        for entry in entries {
            let title = norm(entry.title)
            guard !title.isEmpty else { continue }

            var score = 0.0
            for index in readings.indices {
                let matchOnTitle = titleScore(index, title)
                guard readings[index].scope != nil else {
                    score = max(score, matchOnTitle)
                    continue
                }
                // Scoped reading: the title part must match this note and the scope part
                // one of its ancestors (the direct parent counts a little more).
                guard matchOnTitle >= 0.6, !entry.path.isEmpty else { continue }
                // Compare the scope with each ancestor and with joined runs of ancestors
                // ("leapstudio subnote"). Skipping levels costs a little, so the direct
                // child beats a deeper note with the same title.
                var matchOnScope = 0.0
                let path = entry.path.map(norm)
                let parentIndex = path.count - 1
                for start in path.indices {
                    for end in start...parentIndex where end - start < 3 {
                        let joined = path[start...end].joined(separator: " ")
                        let skippedLevels = parentIndex - end
                        let penalty = min(Double(skippedLevels), 2) * 0.2
                        matchOnScope = max(matchOnScope, scopeScore(index, joined) - penalty)
                    }
                }
                guard matchOnScope >= 0.6 else { continue }
                score = max(score, 0.55 * matchOnTitle + 0.45 * matchOnScope + 0.02)
            }
            guard score >= 0.3 else { continue }

            // Small tie-breakers: notes that contain other notes, notes near where the
            // user is, shallow notes, and open notes are more likely destinations.
            if store.childCount(for: entry.id) > 0 { score += 0.03 }
            // Bigger than the ambiguity margin, so a duplicate title near the user wins.
            // The note the cursor is on wins over everything nearby: "open todo" while
            // editing the TODO row opens that row.
            if entry.id == currentID {
                score += 0.2
            } else if nearby.contains(entry.id) {
                score += 0.1
            }
            score -= Double(min(entry.path.count, 10)) * 0.004
            if entry.isComplete { score -= 0.02 }

            scored.append(NoteNavigationCandidate(
                id: entry.id, title: entry.title, path: entry.path, score: score,
                proximity: proximity[entry.id] ?? .max
            ))
        }
        return scored.sorted { $0.score > $1.score }
    }

    /// For every note related to the open one, the number of levels up from the open
    /// note to their nearest shared ancestor: 0 for the open note and everything inside
    /// it, 1 for its parent and the parent's other subnotes, and so on up to the top.
    private static func proximityLevels(of currentID: UUID?, in store: OutlineStore) -> [UUID: Int] {
        guard let currentID else { return [:] }
        var levels: [UUID: Int] = [:]
        func collect(_ item: OutlineItem, level: Int) {
            guard levels[item.id] == nil else { return }
            levels[item.id] = level
            for child in item.children { collect(child, level: level) }
        }
        var ancestor: UUID? = currentID
        var level = 0
        while let id = ancestor {
            if let item = store.item(for: id) { collect(item, level: level) }
            ancestor = store.parentID(for: id)
            level += 1
        }
        return levels
    }

    /// Notes under the current note, its siblings and their subnotes (the page the user
    /// is looking at), plus its ancestors.
    private static func nearbyIDs(of currentID: UUID?, in store: OutlineStore) -> Set<UUID> {
        guard let currentID else { return [] }
        var ids = Set<UUID>()
        func collect(_ item: OutlineItem) {
            for child in item.children {
                ids.insert(child.id)
                collect(child)
            }
        }
        let parentID = store.parentID(for: currentID)
        var ancestor = parentID
        while let id = ancestor {
            ids.insert(id)
            ancestor = store.parentID(for: id)
        }
        if let parentID, let parent = store.item(for: parentID) {
            collect(parent)
        } else if let node = store.item(for: currentID) {
            collect(node)
        }
        return ids
    }

    /// 0…1 similarity between a spoken or typed phrase and a note title.
    static func similarity(query: String, queryTokens: [String], title: String) -> Double {
        if query == title { return 1 }

        var best = 0.0
        // "groceries" → "Groceries for the party". The reverse (a longer request than the
        // title) is handled by trying shorter readings of the request instead.
        if title.hasPrefix(query + " ") {
            best = max(best, 0.72 + 0.2 * Double(query.count) / Double(title.count))
        }

        // "book" → "Books to read": the request matches the title's first words.
        let titleTokens = tokens(title)
        if !queryTokens.isEmpty, queryTokens.count < titleTokens.count,
           zip(queryTokens, titleTokens).allSatisfy({ tokenMatch($0, $1) >= 0.8 }) {
            best = max(best, 0.7 + 0.2 * Double(queryTokens.count) / Double(titleTokens.count))
        }

        // Token overlap, tolerant of small spelling or speech errors.
        if !queryTokens.isEmpty, !titleTokens.isEmpty {
            var matched = 0.0
            for token in queryTokens {
                matched += titleTokens.map { tokenMatch(token, $0) }.max() ?? 0
            }
            let recall = matched / Double(queryTokens.count)
            let precision = matched / Double(titleTokens.count)
            if recall > 0 {
                let f1 = 2 * precision * recall / (precision + recall)
                best = max(best, 0.9 * f1 + 0.05 * recall)
            }
        }

        // Whole-string edit distance catches run-together or mis-split words.
        if title.count <= 80 {
            let distance = levenshtein(query, title)
            let ratio = 1 - Double(distance) / Double(max(query.count, title.count))
            best = max(best, ratio * 0.9)
        }
        return min(best, 0.99)
    }

    private static func tokenMatch(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        if singular(a) == singular(b) { return 0.95 }
        if a.count >= 3, b.hasPrefix(a) { return 0.8 }
        let longest = max(a.count, b.count)
        guard longest >= 4 else { return 0 }
        let distance = levenshtein(a, b)
        if distance == 1 { return 0.8 }
        if distance == 2, longest >= 7 { return 0.65 }
        return 0
    }

    private static func singular(_ word: String) -> String {
        if word.hasSuffix("ies"), word.count > 4 { return String(word.dropLast(3)) + "y" }
        if word.hasSuffix("es"), word.count > 4 { return String(word.dropLast(2)) }
        if word.hasSuffix("s"), word.count > 3 { return String(word.dropLast()) }
        return word
    }

    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        var result = ""
        var lastWasSpace = true
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                result.append(" ")
                lastWasSpace = true
            }
        }
        // Speech gives "q three", titles say "Q3": spell numbers as digits on both sides.
        let words = result.trimmingCharacters(in: .whitespaces).split(separator: " ").map { numberWords[String($0)] ?? String($0) }
        return words.joined(separator: " ")
    }

    private static let numberWords = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12",
        "first": "1", "second": "2", "third": "3"
    ]

    private static func tokens(_ normalized: String) -> [String] {
        normalized.split(separator: " ").map(String.init)
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}
