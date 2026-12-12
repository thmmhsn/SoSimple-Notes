//
//  DraftRouting.swift
//  SoSimple
//
//  Decides where a draft belongs. The outline is split into headers (notes that hold
//  other notes, such as "Acme › Website › Todos") and plain notes. A draft names a
//  place loosely ("website todo: fix the footer", "app idea: …"), so it is routed in two
//  steps: a fast local matcher scores every header path against the words, and an
//  OpenAI model (Responses API with function calls) makes the final decision, splits
//  several thoughts into separate notes and cleans up the dictated text.
//

import Foundation
import Security

// MARK: - Text helpers

/// Word matching shared by the Mac and iPhone apps (same rules as the note navigator).
enum DraftText {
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
        return result.trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .map { numberWords[String($0)] ?? String($0) }
            .joined(separator: " ")
    }

    private static let numberWords = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
        "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11", "twelve": "12",
        "first": "1", "second": "2", "third": "3"
    ]

    /// Damerau–Levenshtein distance; stops early once every row exceeds `limit`.
    static func editDistance(_ a: String, _ b: String, limit: Int = .max) -> Int {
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

// MARK: - Headers

/// A note that other notes are filed under.
struct DraftHeader: Identifiable, Hashable {
    let id: UUID
    let title: String
    /// Titles from the top level down to and including this header.
    let path: [String]

    var level: Int { path.count - 1 }
    var pathText: String { path.joined(separator: " › ") }
}

enum DraftHeaderIndex {
    /// Every header in the outline, in outline order.
    ///
    /// A note counts as a header when it already has subnotes, or when it sits at the top
    /// level (top-level notes are areas such as a company or "Personal"). Completed notes
    /// without subnotes, empty titles and long sentence-like notes are treated as notes.
    static func headers(in items: [OutlineItem]) -> [DraftHeader] {
        var result: [DraftHeader] = []
        func walk(_ item: OutlineItem, path: [String], depth: Int) {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }
            let itemPath = path + [title]
            if isHeader(item, title: title, depth: depth) {
                result.append(DraftHeader(id: item.id, title: title, path: itemPath))
            }
            for child in item.children {
                walk(child, path: itemPath, depth: depth + 1)
            }
        }
        for item in items { walk(item, path: [], depth: 0) }
        return result
    }

    static func isHeader(_ item: OutlineItem, title: String, depth: Int) -> Bool {
        if !item.children.isEmpty { return true }
        if item.isComplete { return false }
        if depth == 0 { return title.count <= 60 }
        // An empty list such as "TODO" or "Ideas" is still a place to file things.
        let titleWords = words(title)
        return titleWords.count <= 3 && titleWords.contains { containerWords.contains($0) }
    }

    /// Titles that name a list rather than a single note.
    static let containerWords: Set<String> = [
        "todo", "todos", "task", "tasks", "idea", "ideas", "notes", "backlog", "bugs", "inbox",
        "later", "someday", "questions", "features", "issues", "links", "reading", "watchlist"
    ]

    private static let stopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "for", "and", "or", "my", "our", "this", "that",
        "under", "into", "inside", "add", "put", "save", "file", "note", "notes", "list", "folder",
        "section", "page", "please", "um", "uh", "so", "just", "new"
    ]

    /// Normalized words, with "to do", "to-dos" and "todo's" read as one word.
    static func words(_ text: String) -> [String] {
        mergeToDo(DraftText.normalize(text).split(separator: " ").map(String.init))
    }

    private static func mergeToDo(_ words: [String]) -> [String] {
        var result: [String] = []
        var index = 0
        while index < words.count {
            if words[index] == "to", index + 1 < words.count, ["do", "dos"].contains(words[index + 1]) {
                result.append("todo" + (words[index + 1] == "dos" ? "s" : ""))
                index += 2
            } else if words[index] == "todo", index + 1 < words.count, words[index + 1] == "s" {
                result.append("todos")
                index += 2
            } else {
                result.append(words[index])
                index += 1
            }
        }
        return result
    }

    /// Words that only lead into the note after the place is named: "… to-dos, and to-do
    /// saying dark mode support".
    private static let leadInWords: Set<String> = [
        "and", "to", "the", "a", "an", "for", "in", "under", "into", "inside", "on", "add", "put", "save",
        "file", "note", "saying", "says", "say", "that", "with", "item", "called", "named", "is", "it",
        "colon", "um", "uh", "so", "okay", "ok", "please", "list", "my", "new", "of", "also", "then",
        "another", "one", "entry", "write", "down", "remember", "reminder", "remind", "me"
    ]

    /// Removes the spoken place from the start of a note: when the text opens with words
    /// from `path` (and lead-in words around them), the note starts at the first other word.
    /// "Agent Conductor to-dos and to-do saying dark mode support" → "Dark mode support".
    static func strippingPlace(from text: String, path: [String]) -> String {
        let pathWords = Set(path.flatMap { words($0) }).subtracting(leadInWords)
        guard !pathWords.isEmpty,
              let regex = try? NSRegularExpression(pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}]+)?")
        else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        let tokens = matches.map { (range: $0.range, word: DraftText.normalize(nsText.substring(with: $0.range))) }

        // Path words joined without a space in the title ("AgentConductor") are spoken as
        // two ("agent conductor"); accept runs of tokens that join into a path word.
        func pathMatchLength(at index: Int) -> Int {
            var joined = ""
            var best = 0
            for length in 1...min(3, tokens.count - index) {
                joined += tokens[index + length - 1].word.replacingOccurrences(of: " ", with: "")
                // Single words match loosely ("todo" ↔ "todos"); joined ones must match
                // the whole title word ("agent conductor" ↔ "agentconductor").
                let matches = length == 1
                    ? pathWords.contains { sameWord(joined, $0) }
                    : pathWords.contains { $0 == joined || ($0.count >= 6 && DraftText.editDistance($0, joined, limit: 1) <= 1) }
                if matches { best = length }
            }
            return best
        }

        var index = 0
        var sawPlace = false
        while index < tokens.count {
            let word = tokens[index].word
            if word == "to", index + 1 < tokens.count, ["do", "dos"].contains(tokens[index + 1].word) {
                let merged = tokens[index + 1].word == "dos" ? "todos" : "todo"
                if pathWords.contains(where: { sameWord(merged, $0) }) { sawPlace = true }
                index += 2
                continue
            }
            let length = pathMatchLength(at: index)
            if length > 0 {
                sawPlace = true
                index += length
            } else if leadInWords.contains(word) || ["do", "dos"].contains(word) && sawPlace {
                index += 1
            } else {
                break
            }
        }
        guard sawPlace, index > 0, index < tokens.count else { return text }
        var rest = nsText.substring(from: tokens[index].range.location).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return text }
        rest = rest.prefix(1).uppercased() + rest.dropFirst()
        return rest
    }

    static func sameWord(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // "todo" ↔ "todos", "idea" ↔ "ideas"
        if a.count >= 3, b.count >= 3, a.hasPrefix(b) || b.hasPrefix(a), abs(a.count - b.count) <= 2 { return true }
        if a.count >= 4, b.count >= 4, a.hasPrefix(b) || b.hasPrefix(a) { return true }
        return a.count >= 5 && b.count >= 5 && DraftText.editDistance(a, b, limit: 1) <= 1
    }

    /// Headers whose path matches a spoken place, best first.
    ///
    /// The header's own title must match; words that match its ancestors only help to
    /// pick between same-named headers. "project todo" prefers "Company › Project ›
    /// Todos" over "Company › Project" (every word is used) and over "Company › Other ›
    /// Todos" (the ancestor matches).
    static func rank(_ phrase: String, in headers: [DraftHeader], limit: Int = 8) -> [(header: DraftHeader, score: Double)] {
        let queryWords = words(phrase).filter { !stopWords.contains($0) }
        guard !queryWords.isEmpty else { return [] }

        var scored: [(header: DraftHeader, score: Double, order: Int)] = []
        for (order, header) in headers.enumerated() {
            let segments = header.path.map { words($0) }
            guard let leafWords = segments.last, !leafWords.isEmpty else { continue }
            let leafMatched = leafWords.filter { leafWord in queryWords.contains { sameWord($0, leafWord) } }.count
            guard leafMatched > 0 else { continue }
            let leafCoverage = Double(leafMatched) / Double(leafWords.count)

            let allPathWords = segments.flatMap { $0 }
            let queryMatched = queryWords.filter { word in allPathWords.contains { sameWord(word, $0) } }.count
            let queryCoverage = Double(queryMatched) / Double(queryWords.count)

            // Later spoken words usually name the deeper place ("project todo").
            var orderBonus = 0.0
            if let lastWord = queryWords.last, leafWords.contains(where: { sameWord(lastWord, $0) }) {
                orderBonus = 0.1
            }
            let score = queryCoverage + 0.8 * leafCoverage + orderBonus - 0.01 * Double(header.level)
            scored.append((header, score, order))
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .prefix(limit)
            .map { ($0.header, $0.score) }
    }

    /// A header the phrase names clearly enough to file without asking: it uses every
    /// word and beats the runner-up.
    static func confidentMatch(_ phrase: String, in headers: [DraftHeader]) -> DraftHeader? {
        let ranked = rank(phrase, in: headers, limit: 2)
        guard let best = ranked.first, best.score >= 1.7 else { return nil }
        if ranked.count > 1, ranked[1].score > best.score - 0.15 { return nil }
        return best.header
    }

    /// Routes a draft without a model: "website todo: fix footer", "fix footer to
    /// website todo" or "fix footer under website todo". Anything else stays unfiled.
    static func localRoute(_ text: String, headers: [DraftHeader]) -> DraftRoute {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let colon = trimmed.firstIndex(of: ":") {
            let place = String(trimmed[..<colon])
            let note = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty, let header = confidentMatch(place, in: headers) {
                return DraftRoute(text: strippingPlace(from: note, path: header.path), headerID: header.id)
            }
        }
        let lowered = trimmed.lowercased()
        for marker in [" to ", " under ", " in ", " into "] {
            guard let range = lowered.range(of: marker, options: .backwards) else { continue }
            let place = String(trimmed[range.upperBound...])
            let note = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty, let header = confidentMatch(place, in: headers) {
                return DraftRoute(text: stripLeadingCommand(note), headerID: header.id)
            }
        }
        return DraftRoute(text: trimmed, headerID: nil, isUnfiled: true)
    }

    private static func stripLeadingCommand(_ text: String) -> String {
        for prefix in ["add ", "put ", "save ", "write down ", "note "] where text.lowercased().hasPrefix(prefix) {
            let rest = String(text.dropFirst(prefix.count))
            return rest.prefix(1).uppercased() + rest.dropFirst()
        }
        return text
    }
}

/// Where one draft should go.
struct DraftRoute: Equatable {
    var text: String
    /// The header to file under; nil with `isUnfiled == false` means the top level.
    var headerID: UUID?
    /// A new header to create under `headerID` first, when nothing fitting exists.
    var newHeader: String?
    /// No place could be decided; the user picks one.
    var isUnfiled = false
}

// MARK: - OpenAI settings

enum OpenAISettings {
    static let transcriptionModelKey = "DraftsTranscriptionModel"
    static let routingModelKey = "DraftsRoutingModel"
    static let defaultTranscriptionModel = "gpt-transcribe"
    /// Older speech models OpenAI is retiring; a saved choice of one uses the default instead.
    static let retiredTranscriptionModels: Set<String> = [
        "whisper-1", "gpt-4o-transcribe", "gpt-4o-mini-transcribe"
    ]
    static let defaultRoutingModel = "gpt-4.1-mini"

    static var transcriptionModel: String {
        let value = UserDefaults.standard.string(forKey: transcriptionModelKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return value.isEmpty || retiredTranscriptionModels.contains(value) ? defaultTranscriptionModel : value
    }

    static var routingModel: String {
        let value = UserDefaults.standard.string(forKey: routingModelKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return value.isEmpty ? defaultRoutingModel : value
    }

    /// The saved key, or `OPENAI_API_KEY` from the environment.
    static var apiKey: String? {
        if let saved = OpenAIKeychain.read(), !saved.isEmpty { return saved }
        let environment = ProcessInfo.processInfo.environment["OPENAI_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (environment?.isEmpty ?? true) ? nil : environment
    }

    static var hasAPIKey: Bool { apiKey != nil }
}

/// Stores the OpenAI API key in the login keychain.
enum OpenAIKeychain {
    private static let service = "com.th.SoSimple.openai"
    private static let account = "api-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func read() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var query = baseQuery
        query[kSecValueData as String] = data
        query[kSecAttrLabel as String] = "Subnote OpenAI API key"
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

// MARK: - OpenAI client

enum OpenAIError: LocalizedError {
    case missingAPIKey
    case requestFailed(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Add an OpenAI API key in Drafts settings to use voice drafts."
        case .requestFailed(let message):
            return message
        case .invalidResponse:
            return "OpenAI returned an unexpected response."
        }
    }
}

enum OpenAIClient {
    static let baseURL = URL(string: "https://api.openai.com/v1")!

    private static func authorizedRequest(path: String) throws -> URLRequest {
        guard let key = OpenAISettings.apiKey else { throw OpenAIError.missingAPIKey }
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 90
        return request
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost].contains(error.code) {
            throw OpenAIError.requestFailed("Couldn't reach OpenAI. Check your internet connection.")
        } catch {
            throw OpenAIError.requestFailed(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let message = (object?["error"] as? [String: Any])?["message"] as? String
            if status == 401 {
                throw OpenAIError.requestFailed("OpenAI rejected the API key. Check it in Drafts settings.")
            }
            throw OpenAIError.requestFailed(message ?? "OpenAI request failed (HTTP \(status)).")
        }
        return data
    }

    /// Checks that the key works.
    static func verifyKey() async throws {
        var request = try authorizedRequest(path: "models")
        request.timeoutInterval = 20
        _ = try await send(request)
    }

    /// Speech to text. `prompt` lists words the speaker is likely to use (header titles).
    static func transcribe(fileURL: URL, prompt: String?) async throws -> String {
        var request = try authorizedRequest(path: "audio/transcriptions")
        request.httpMethod = "POST"
        let boundary = "Boundary-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", OpenAISettings.transcriptionModel)
        field("response_format", "json")
        if let prompt, !prompt.isEmpty { field("prompt", prompt) }
        let audio = try Data(contentsOf: fileURL)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: \(fileURL.pathExtension.lowercased() == "wav" ? "audio/wav" : "audio/mp4")\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        let data = try await send(request)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else { throw OpenAIError.invalidResponse }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One call to the Responses API. Returns the decoded JSON object.
    static func createResponse(_ body: [String: Any]) async throws -> [String: Any] {
        var request = try authorizedRequest(path: "responses")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await send(request)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIError.invalidResponse
        }
        return object
    }
}

// MARK: - Router

/// Files drafts with a small, fast OpenAI model using function calls.
enum DraftRouter {
    /// Headers listed in full in the prompt. Bigger outlines list the top levels and let
    /// the model search for the rest.
    static let fullListLimit = 400
    static let maxTurns = 4

    static let instructions = """
    You file quick notes into the user's outline. The user dictated or typed them while busy, without going to the right place first.

    The outline has HEADERS (notes that hold other notes) shown as `ref: Path › To › Header`. Notes are filed as subnotes of a header.

    For the input:
    1. Split it into separate notes only when it holds several unrelated thoughts or a spoken list of items. Keep one thought as one note.
    2. Clean each note: drop filler words, false starts and the routing words ("add to project todo", "put this under ideas", "app idea:"). Follow self-corrections ("no wait", "actually"). Fix obvious transcription mistakes, using header titles as hints. Otherwise keep the user's wording. Start with a capital letter. No trailing period for short items.
    3. Pick a header for each note:
       - When the user names a place, match its path. Match the most specific (last) header title first, then use the other spoken words to choose between same-named headers in different branches. "project todo" means the Todos header under Project, not Project itself, and not a Todos header under another project.
       - When several headers match equally and the earlier words don't decide, prefer the one under `current_note` if given.
       - When no place is named, pick the header whose topic clearly fits ("app idea" → an Ideas or App ideas header).
       - When nothing fits but a parent clearly does, set `header` to that parent and `new_header` to a short title for a new header to create under it (e.g. "App ideas"). Use `new_header` with `header: null` for a new top-level header.
       - When you really can't tell, set both `header` and `new_header` to null. Never guess a random header.
    Example: with headers "h4: Leap Studio › In development › AgentConductor" and "h5: Leap Studio › In development › AgentConductor › TODO", the input "Agent Conductor to-dos and to-do saying dark mode support" is one note: text "Dark mode support", header "h5". The place words never stay in the text.
    Use only refs you were given. If the list says some headers are not shown, call search_headers before deciding.
    Finish by calling file_notes exactly once with every note.
    """

    private static let fileNotesTool: [String: Any] = [
        "type": "function",
        "name": "file_notes",
        "description": "File the cleaned notes. Call once with every note from the input.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["notes"],
            "properties": [
                "notes": [
                    "type": "array",
                    "items": [
                        "type": "object",
                        "additionalProperties": false,
                        "required": ["text", "header", "new_header"],
                        "properties": [
                            "text": ["type": "string", "description": "The cleaned note text."],
                            "header": ["type": ["string", "null"], "description": "Ref of the header to file under, or null."],
                            "new_header": ["type": ["string", "null"], "description": "Title of a new header to create under `header` first, or null."]
                        ]
                    ]
                ]
            ]
        ]
    ]

    private static let searchTool: [String: Any] = [
        "type": "function",
        "name": "search_headers",
        "description": "Search all headers by words from their path. Returns matching refs and paths.",
        "strict": true,
        "parameters": [
            "type": "object",
            "additionalProperties": false,
            "required": ["query"],
            "properties": [
                "query": ["type": "string", "description": "Words naming the place, e.g. \"website todo\"."]
            ]
        ]
    ]

    /// - Parameter currentID: the note open in the editor, used only to break ties.
    static func route(_ text: String, headers: [DraftHeader], currentID: UUID?) async throws -> [DraftRoute] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var refByID: [UUID: String] = [:]
        var headerByRef: [String: DraftHeader] = [:]
        for (index, header) in headers.enumerated() {
            let ref = "h\(index + 1)"
            refByID[header.id] = ref
            headerByRef[ref] = header
        }
        func line(_ header: DraftHeader) -> String { "\(refByID[header.id] ?? "?"): \(header.pathText)" }

        let listsAll = headers.count <= fullListLimit
        let listed = listsAll ? headers : headers.filter { $0.level <= 1 }
        var prompt = "HEADERS\(listsAll ? "" : " (top two levels only; \(headers.count - listed.count) more not shown, use search_headers)"):\n"
        prompt += listed.isEmpty ? "(none yet)\n" : listed.map(line).joined(separator: "\n") + "\n"

        let candidates = DraftHeaderIndex.rank(trimmed, in: headers, limit: 6)
        if !candidates.isEmpty {
            prompt += "\nLIKELY MATCHES by title words:\n" + candidates.map { line($0.header) }.joined(separator: "\n") + "\n"
        }
        if let currentID, let ref = refByID[currentID], let header = headerByRef[ref] {
            prompt += "\ncurrent_note: \(line(header))\n"
        }
        prompt += "\nINPUT:\n\(trimmed)"

        var tools: [[String: Any]] = [fileNotesTool]
        if !listsAll { tools.append(searchTool) }

        var body: [String: Any] = [
            "model": OpenAISettings.routingModel,
            "instructions": instructions,
            "input": [["role": "user", "content": prompt]],
            "tools": tools,
            "tool_choice": "required",
            "parallel_tool_calls": false
        ]

        for _ in 0..<maxTurns {
            let response = try await OpenAIClient.createResponse(body)
            let calls = (response["output"] as? [[String: Any]] ?? []).filter { ($0["type"] as? String) == "function_call" }
            guard !calls.isEmpty, let responseID = response["id"] as? String else { throw OpenAIError.invalidResponse }

            var outputs: [[String: Any]] = []
            for call in calls {
                let name = call["name"] as? String
                let callID = call["call_id"] as? String ?? ""
                let arguments = (call["arguments"] as? String)
                    .flatMap { $0.data(using: .utf8) }
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

                if name == "file_notes" {
                    let notes = arguments["notes"] as? [[String: Any]] ?? []
                    let routes = notes.compactMap { note -> DraftRoute? in
                        let text = (note["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        guard !text.isEmpty else { return nil }
                        let header = (note["header"] as? String).flatMap { headerByRef[$0] }
                        let newHeader = (note["new_header"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let hasNewHeader = !(newHeader?.isEmpty ?? true)
                        // Small models sometimes leave the spoken place in the text.
                        let placePath = (header?.path ?? []) + (hasNewHeader ? [newHeader ?? ""] : [])
                        return DraftRoute(
                            text: DraftHeaderIndex.strippingPlace(from: text, path: placePath),
                            headerID: header?.id,
                            newHeader: hasNewHeader ? newHeader : nil,
                            isUnfiled: header == nil && !hasNewHeader
                        )
                    }
                    if !routes.isEmpty { return routes }
                    throw OpenAIError.invalidResponse
                }

                let query = arguments["query"] as? String ?? ""
                let hits = DraftHeaderIndex.rank(query, in: headers, limit: 10).map { line($0.header) }
                outputs.append([
                    "type": "function_call_output",
                    "call_id": callID,
                    "output": hits.isEmpty ? "No matching headers." : hits.joined(separator: "\n")
                ])
            }

            body["previous_response_id"] = responseID
            body["input"] = outputs
            if outputs.isEmpty { throw OpenAIError.invalidResponse }
        }
        throw OpenAIError.requestFailed("The model didn't decide where to file the draft.")
    }
}
