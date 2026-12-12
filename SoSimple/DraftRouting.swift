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
        return depth == 0 && title.count <= 60
    }

    private static let stopWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "for", "and", "or", "my", "our", "this", "that",
        "under", "into", "inside", "add", "put", "save", "file", "note", "notes", "list", "folder",
        "section", "page", "please", "um", "uh", "so", "just", "new"
    ]

    static func words(_ text: String) -> [String] {
        NoteNavigator.normalize(text).split(separator: " ").map(String.init)
    }

    static func sameWord(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // "todo" ↔ "todos", "idea" ↔ "ideas"
        if a.count >= 3, b.count >= 3, a.hasPrefix(b) || b.hasPrefix(a), abs(a.count - b.count) <= 2 { return true }
        if a.count >= 4, b.count >= 4, a.hasPrefix(b) || b.hasPrefix(a) { return true }
        return a.count >= 5 && b.count >= 5 && InstructionSpellFixer.editDistance(a, b, limit: 1) <= 1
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
                return DraftRoute(text: note, headerID: header.id)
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
    static let defaultTranscriptionModel = "gpt-4o-mini-transcribe"
    static let defaultRoutingModel = "gpt-4.1-mini"

    static var transcriptionModel: String {
        let value = UserDefaults.standard.string(forKey: transcriptionModelKey)?.trimmingCharacters(in: .whitespaces) ?? ""
        return value.isEmpty ? defaultTranscriptionModel : value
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
            return "Add an OpenAI API key in Settings (⌘,) › Drafts to use voice drafts."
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
                throw OpenAIError.requestFailed("OpenAI rejected the API key. Check it in Settings (⌘,) › Drafts.")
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
                        return DraftRoute(
                            text: text,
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
