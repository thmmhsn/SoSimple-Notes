import Foundation

// The AI bar's agent. It works like a coding agent on a large codebase: the model first
// gets a short map of the note (big branches collapsed), can ask to expand or search
// for what it needs, answers with small edit operations, and gets one chance to fix
// operations that don't apply.

/// One note as the model sees it. Existing notes carry a short `ref` ("n1", "n2", …) so
/// the model never has to copy UUIDs. Default values are left out to keep the map short.
struct AIMapNode: Encodable {
    let ref: String
    let title: String
    var done: Bool?
    var tags: [String]?
    var children: [AIMapNode]?
    /// Number of direct subnotes that exist but aren't shown.
    var hidden: Int?
}

/// One change returned by the model. Every field is optional so loose answers from a
/// small model still decode; unusable operations are reported back to the model.
struct AIEditOperation: Decodable {
    var op: String?
    var ref: String?
    var id: String?
    var parent: String?
    var after: String?
    var title: String?
    var done: Bool?
    var tags: [String]?
    var order: [String]?
    var by: String?

    private enum CodingKeys: String, CodingKey {
        case op, type, action, ref, id, parent, after, title, done, isComplete, tags, order, by
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String? {
            if let value = try? container.decodeIfPresent(String.self, forKey: key) { return value }
            if let value = try? container.decodeIfPresent(Int.self, forKey: key) { return String(value) }
            return nil
        }
        op = (string(.op) ?? string(.type) ?? string(.action))?.lowercased()
        ref = string(.ref)
        id = string(.id)
        parent = string(.parent)
        after = string(.after)
        title = string(.title)
        done = (try? container.decodeIfPresent(Bool.self, forKey: .done))
            ?? (try? container.decodeIfPresent(Bool.self, forKey: .isComplete))
        tags = try? container.decodeIfPresent([String].self, forKey: .tags)
        order = try? container.decodeIfPresent([String].self, forKey: .order)
        by = string(.by)?.lowercased()
    }
}

/// Applies model operations to a copy of the note. Existing notes keep their ids and all
/// other fields. Operations that can't be applied are skipped and described in
/// `problems`, so the model can be asked to fix them.
enum AIEditOperationApplier {
    struct Result {
        var item: OutlineItem
        var applied: Int
        var problems: [String]
    }

    private final class Node {
        var item: OutlineItem
        var children: [Node] = []
        weak var parent: Node?

        init(item: OutlineItem) {
            var item = item
            item.children = []
            self.item = item
        }

        func isDescendant(of other: Node) -> Bool {
            var current = parent
            while let node = current {
                if node === other { return true }
                current = node.parent
            }
            return false
        }

        func build() -> OutlineItem {
            var result = item
            result.children = children.map { $0.build() }
            return result
        }
    }

    /// - Parameter itemsByRef: the refs the model is allowed to use (the ones it was shown).
    static func apply(
        _ operations: [AIEditOperation],
        to root: OutlineItem,
        rootRef: String,
        itemsByRef: [String: OutlineItem]
    ) -> Result {
        var nodesByID: [UUID: Node] = [:]
        func makeNode(_ item: OutlineItem, parent: Node?) -> Node {
            let node = Node(item: item)
            node.parent = parent
            nodesByID[item.id] = node
            node.children = item.children.map { makeNode($0, parent: node) }
            return node
        }
        let rootNode = makeNode(root, parent: nil)

        var nodesByRef: [String: Node] = [:]
        for (ref, item) in itemsByRef {
            if let node = nodesByID[item.id] { nodesByRef[ref] = node }
        }
        nodesByRef[rootRef] = rootNode

        func clean(_ ref: String?) -> String? {
            guard let ref = ref?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty,
                  ref.lowercased() != "null" else { return nil }
            return ref
        }
        func resolve(_ ref: String?) -> Node? {
            clean(ref).flatMap { nodesByRef[$0] }
        }

        func insert(_ node: Node, into parent: Node, after siblingRef: String?) {
            node.parent = parent
            if let sibling = resolve(siblingRef),
               let index = parent.children.firstIndex(where: { $0 === sibling }) {
                parent.children.insert(node, at: index + 1)
            } else {
                parent.children.append(node)
            }
        }

        func detach(_ node: Node) {
            node.parent?.children.removeAll { $0 === node }
            node.parent = nil
        }

        var applied = 0
        var problems: [String] = []
        for (index, operation) in operations.enumerated() {
            let label = "op \(index + 1) (\(operation.op ?? "missing op"))"
            func unknown(_ field: String, _ ref: String?) {
                if let ref = clean(ref) {
                    problems.append("\(label): no visible note has \(field) \"\(ref)\". Use a ref you were shown, or expand or search first.")
                } else {
                    problems.append("\(label): \"\(field)\" is missing.")
                }
            }

            switch operation.op {
            case "add", "create", "insert":
                let title = operation.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !title.isEmpty else {
                    problems.append("\(label): \"title\" is missing or empty.")
                    continue
                }
                let parent: Node
                if clean(operation.parent) == nil {
                    parent = rootNode
                } else if let resolved = resolve(operation.parent) {
                    parent = resolved
                } else {
                    unknown("parent", operation.parent)
                    continue
                }
                let node = Node(item: OutlineItem(
                    title: title,
                    isComplete: operation.done ?? false,
                    tags: operation.tags ?? []
                ))
                insert(node, into: parent, after: operation.after)
                if let newID = clean(operation.id), nodesByRef[newID] == nil {
                    nodesByRef[newID] = node
                }
                applied += 1

            case "update", "edit", "rename", "set":
                guard let node = resolve(operation.ref) else { unknown("ref", operation.ref); continue }
                if let title = operation.title { node.item.title = title }
                if let done = operation.done { node.item.isComplete = done }
                if let tags = operation.tags { node.item.tags = tags }
                applied += 1

            case "delete", "remove":
                guard let node = resolve(operation.ref) else { unknown("ref", operation.ref); continue }
                guard node !== rootNode, node.parent != nil else {
                    problems.append("\(label): the root note can't be deleted.")
                    continue
                }
                detach(node)
                applied += 1

            case "move":
                guard let node = resolve(operation.ref) else { unknown("ref", operation.ref); continue }
                guard let parent = resolve(operation.parent) else { unknown("parent", operation.parent); continue }
                guard node !== rootNode, parent !== node, !parent.isDescendant(of: node) else {
                    problems.append("\(label): a note can't be moved into itself or its own subnotes.")
                    continue
                }
                detach(node)
                insert(node, into: parent, after: operation.after)
                applied += 1

            case "sort" where operation.order == nil:
                let parent: Node
                if clean(operation.parent ?? operation.ref) == nil {
                    parent = rootNode
                } else if let resolved = resolve(operation.parent ?? operation.ref) {
                    parent = resolved
                } else {
                    unknown("parent", operation.parent ?? operation.ref)
                    continue
                }
                let titleOrder: (Node, Node) -> Bool = {
                    $0.item.title.localizedStandardCompare($1.item.title) == .orderedAscending
                }
                switch operation.by {
                case "title_desc", "desc", "z-a":
                    parent.children.sort { titleOrder($1, $0) }
                case "done", "completed":
                    parent.children = parent.children.filter { $0.item.isComplete } + parent.children.filter { !$0.item.isComplete }
                case "open", "not_done", "undone", "incomplete":
                    parent.children = parent.children.filter { !$0.item.isComplete } + parent.children.filter { $0.item.isComplete }
                default:
                    parent.children.sort(by: titleOrder)
                }
                applied += 1

            case "reorder", "sort":
                guard let parent = resolve(operation.parent ?? operation.ref) else {
                    unknown("parent", operation.parent ?? operation.ref)
                    continue
                }
                guard let order = operation.order else {
                    problems.append("\(label): \"order\" is missing.")
                    continue
                }
                var remaining = parent.children
                var reordered: [Node] = []
                for ref in order {
                    guard let node = resolve(ref), let index = remaining.firstIndex(where: { $0 === node }) else {
                        problems.append("\(label): \"\(ref)\" is not a visible subnote of \"\(operation.parent ?? operation.ref ?? "")\".")
                        continue
                    }
                    reordered.append(remaining.remove(at: index))
                }
                parent.children = reordered + remaining
                applied += 1

            default:
                problems.append("\(label): unknown op. Use add, update, delete, move, sort or reorder.")
            }
        }

        return Result(item: rootNode.build(), applied: applied, problems: problems)
    }
}

/// Which notes an AI edit touched, for highlighting: added, renamed, checked or
/// unchecked, retagged, moved to another parent, or put in a different order.
enum AIChangeDiff {
    static func changedIDs(from old: OutlineItem, to new: OutlineItem) -> Set<UUID> {
        struct Entry { let item: OutlineItem; let parentID: UUID? }
        var before: [UUID: Entry] = [:]
        func index(_ item: OutlineItem, parentID: UUID?) {
            before[item.id] = Entry(item: item, parentID: parentID)
            item.children.forEach { index($0, parentID: item.id) }
        }
        index(old, parentID: nil)

        var changed = Set<UUID>()
        func visit(_ item: OutlineItem, parentID: UUID?) {
            if let previous = before[item.id] {
                if previous.item.title != item.title
                    || previous.item.isComplete != item.isComplete
                    || previous.item.tags != item.tags
                    || previous.parentID != parentID {
                    changed.insert(item.id)
                }
                // Reordered children: mark the ones whose order among the kept
                // siblings moved.
                let newOrder = item.children.map(\.id).filter { id in previous.item.children.contains { $0.id == id } }
                let oldOrder = previous.item.children.map(\.id).filter { id in newOrder.contains(id) }
                for (oldID, newID) in zip(oldOrder, newOrder) where oldID != newID {
                    changed.insert(newID)
                }
            } else {
                changed.insert(item.id)
            }
            item.children.forEach { visit($0, parentID: item.id) }
        }
        visit(new, parentID: nil)
        return changed
    }
}

struct OllamaChatMessage: Encodable {
    let role: String
    let content: String
}

private struct OllamaChatRequest: Encodable {
    struct Options: Encodable {
        let temperature: Double
        let num_ctx: Int
    }

    let model: String
    let messages: [OllamaChatMessage]
    let stream: Bool
    let format: String
    let think: Bool
    let keep_alive: String
    let options: Options
}

private struct OllamaChatResponse: Decodable {
    struct Message: Decodable {
        let content: String
    }

    let message: Message?
    let error: String?
}

private struct OllamaErrorResponse: Decodable {
    let error: String
}

enum AINodeEditError: LocalizedError {
    case emptyInstruction
    case missingNode
    case ollamaUnavailable
    case modelMissing(String)
    case failed(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .emptyInstruction:
            return "Type an edit instruction first."
        case .missingNode:
            return "Select or focus a note before editing with AI."
        case .ollamaUnavailable:
            return "Could not reach Ollama at \(OllamaNodeEditor.baseURL.absoluteString). Open Settings (⌘,) to install or start Ollama."
        case .modelMissing(let model):
            return "The model \(model) is not downloaded. Open Settings (⌘,) to download it."
        case .failed(let message):
            return message.isEmpty ? "The local model could not edit this note." : message
        case .invalidResponse:
            return "The local model returned an invalid edit. Try rephrasing the request."
        }
    }
}

/// Everything the agent knows about the notes in scope for one request: a ref for every
/// note, and which refs the model has been shown so far.
private struct AgentNoteScope {
    private(set) var itemsByRef: [String: OutlineItem] = [:]
    private(set) var refsInOrder: [String] = []
    private var refByID: [UUID: String] = [:]
    private var pathByRef: [String: [String]] = [:]
    private(set) var revealed: Set<String> = []

    let rootRef: String
    let rootTitle: String
    let rootItems: [OutlineItem]

    init(rootRef: String, rootTitle: String, rootItems: [OutlineItem]) {
        self.rootRef = rootRef
        self.rootTitle = rootTitle
        self.rootItems = rootItems
        var next = 1
        func walk(_ item: OutlineItem, path: [String]) {
            let ref = "n\(next)"
            next += 1
            itemsByRef[ref] = item
            refByID[item.id] = ref
            refsInOrder.append(ref)
            pathByRef[ref] = path
            for child in item.children {
                walk(child, path: path + [item.title])
            }
        }
        for item in rootItems { walk(item, path: []) }
    }

    /// Scope for an open note: the note itself is n1 and is the root.
    init(note: OutlineItem) {
        self.init(rootRef: "n1", rootTitle: note.title, rootItems: [note])
    }

    var visibleItemsByRef: [String: OutlineItem] {
        itemsByRef.filter { revealed.contains($0.key) }
    }

    func children(ofRef ref: String) -> [OutlineItem] {
        if ref == rootRef, itemsByRef[ref] == nil { return rootItems }
        return itemsByRef[ref]?.children ?? []
    }

    func ref(for item: OutlineItem) -> String? { refByID[item.id] }

    func id(forRef ref: String) -> UUID? { itemsByRef[ref]?.id }

    /// A map of the note under `ref`, expanded breadth-first until about `budget` notes
    /// are shown. A note's subnotes are shown all together or not at all; the ref's own
    /// subnotes are always shown.
    mutating func map(of ref: String, budget: Int) -> AIMapNode? {
        let title: String
        let item = itemsByRef[ref]
        if let item {
            title = item.title
        } else if ref == rootRef {
            title = rootTitle
        } else {
            return nil
        }

        var expanded: Set<String> = [ref]
        var remaining = budget - children(ofRef: ref).count
        var queue = children(ofRef: ref)
        var index = 0
        while index < queue.count, remaining > 0 {
            let candidate = queue[index]
            index += 1
            guard !candidate.children.isEmpty, candidate.children.count <= remaining,
                  let candidateRef = self.ref(for: candidate) else { continue }
            expanded.insert(candidateRef)
            remaining -= candidate.children.count
            queue.append(contentsOf: candidate.children)
        }

        func build(_ ref: String, title: String, done: Bool, tags: [String], children: [OutlineItem]) -> AIMapNode {
            revealed.insert(ref)
            var node = AIMapNode(ref: ref, title: title)
            if done { node.done = true }
            if !tags.isEmpty { node.tags = tags }
            if expanded.contains(ref) {
                let shown = children.compactMap { child -> AIMapNode? in
                    guard let childRef = self.ref(for: child) else { return nil }
                    return build(childRef, title: child.title, done: child.isComplete, tags: child.tags, children: child.children)
                }
                if !shown.isEmpty { node.children = shown }
            } else if !children.isEmpty {
                node.hidden = children.count
            }
            return node
        }
        return build(
            ref,
            title: title,
            done: item?.isComplete ?? false,
            tags: item?.tags ?? [],
            children: children(ofRef: ref)
        )
    }

    struct SearchHit: Encodable {
        let ref: String
        let title: String
        var done: Bool?
        let path: String
        var hidden: Int?
    }

    /// Hidden notes a whole request probably refers to ("rename task 7.1 to …" → the
    /// "Task 7.1" note). Scores the share of the request's meaningful words found in the
    /// title, plus word pairs in the same order, so "6.3" beats "3.6".
    mutating func related(to instruction: String, limit: Int) -> [SearchHit] {
        let commandWords: Set<String> = [
            "a", "an", "the", "to", "as", "of", "in", "on", "for", "and", "or", "it", "is", "my", "this", "that",
            "mark", "done", "undone", "complete", "completed", "rename", "move", "under", "into", "add", "delete",
            "remove", "set", "change", "make", "put", "please", "note", "notes", "called", "named", "tag", "with"
        ]
        let words = NoteNavigator.normalize(instruction).split(separator: " ").map(String.init)
            .filter { !commandWords.contains($0) }
        guard !words.isEmpty else { return [] }
        let pairs = zip(words, words.dropFirst()).map { "\($0) \($1)" }

        func same(_ a: String, _ b: String) -> Bool {
            if a == b { return true }
            if a.count >= 4, b.count >= 4, a.hasPrefix(b) || b.hasPrefix(a) { return true }
            return a.count >= 5 && b.count >= 5 && InstructionSpellFixer.editDistance(a, b, limit: 1) <= 1
        }

        var scored: [(ref: String, score: Double)] = []
        for ref in refsInOrder where ref != rootRef && !revealed.contains(ref) {
            guard let item = itemsByRef[ref] else { continue }
            let titleWords = NoteNavigator.normalize(item.title).split(separator: " ").map(String.init)
            guard !titleWords.isEmpty else { continue }
            let matched = words.filter { word in titleWords.contains { same(word, $0) } }.count
            let recall = Double(matched) / Double(words.count)
            guard matched > 0, recall >= 0.4 else { continue }
            let titlePairs = Set(zip(titleWords, titleWords.dropFirst()).map { "\($0) \($1)" })
            let pairScore = pairs.isEmpty ? 0 : Double(pairs.filter(titlePairs.contains).count) / Double(pairs.count)
            let precision = Double(matched) / Double(titleWords.count)
            scored.append((ref, recall + 0.5 * pairScore + 0.1 * precision))
        }
        let best = scored.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .prefix(limit)
            .map(\.element.ref)
        return best.compactMap { hit(for: $0) }
    }

    private mutating func hit(for ref: String) -> SearchHit? {
        guard let item = itemsByRef[ref] else { return nil }
        revealed.insert(ref)
        var path = pathByRef[ref] ?? []
        if rootRef != "n1" { path.insert(rootTitle, at: 0) }
        var hit = SearchHit(ref: ref, title: item.title, path: path.joined(separator: " › "))
        if item.isComplete { hit.done = true }
        if !item.children.isEmpty { hit.hidden = item.children.count }
        return hit
    }

    /// Notes anywhere in scope whose titles match `query`, best first.
    mutating func search(_ query: String, limit: Int = 8) -> [SearchHit] {
        let normalizedQuery = NoteNavigator.normalize(query)
        guard !normalizedQuery.isEmpty else { return [] }
        let queryTokens = normalizedQuery.split(separator: " ").map(String.init)

        var scored: [(ref: String, score: Double)] = []
        for ref in refsInOrder where ref != rootRef {
            guard let item = itemsByRef[ref] else { continue }
            let title = NoteNavigator.normalize(item.title)
            guard !title.isEmpty else { continue }
            var score = NoteNavigator.similarity(query: normalizedQuery, queryTokens: queryTokens, title: title)
            if title.contains(normalizedQuery) { score = max(score, 0.8) }
            if score >= 0.45 { scored.append((ref, score)) }
        }
        // Stable: equal scores keep outline order.
        let best = scored.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .prefix(limit)

        return best.compactMap { hit(for: $0.element.ref) }
    }
}

/// Edits a focused note directly with a local Ollama model (qwen3.5:9b by default).
/// Override with the `OllamaModel` / `OllamaHost` user defaults or the
/// `SUBNOTE_OLLAMA_MODEL` / `OLLAMA_HOST` environment variables.
enum OllamaNodeEditor {
    static let defaultModel = "qwen3.5:9b"

    static var model: String {
        let environment = ProcessInfo.processInfo.environment
        if let value = UserDefaults.standard.string(forKey: "OllamaModel"), !value.isEmpty { return value }
        if let value = environment["SUBNOTE_OLLAMA_MODEL"], !value.isEmpty { return value }
        return defaultModel
    }

    static var baseURL: URL {
        let environment = ProcessInfo.processInfo.environment
        let rawHost = UserDefaults.standard.string(forKey: "OllamaHost").flatMap { $0.isEmpty ? nil : $0 }
            ?? environment["OLLAMA_HOST"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "http://127.0.0.1:11434"
        let host = rawHost.contains("://") ? rawHost : "http://\(rawHost)"
        return URL(string: host) ?? URL(string: "http://127.0.0.1:11434")!
    }

    static let systemPrompt = """
    You are Subnote's note agent. You either edit one note and its nested subnotes, or move the user to another note.

    You receive JSON with:
    - instruction: what the user wants.
    - path: the notes above the current note, from the top level down. Each has a "ref" and a "title".
    - node: the current note. "title" is its text, "done": true marks a completed task, "tags" are its tags, "children" are its subnotes. Each note has a "ref" id.
    - mode: always "edit_or_navigate".
    - matches: when part of node is collapsed, hidden notes whose titles look like the request, with their path. Their refs can be used directly.
    When node's title is "Home", the user is at the top level and node's children are their top-level notes.

    Words like "this", "it", "the note", "these tasks" or "this list" refer to node and its children.

    LOOKING. Big notes arrive collapsed: a note with "hidden": N has N subnotes you can't see yet. To see more, reply with one of these instead of an answer:
    - {"expand": ["<ref>", ...]} shows the subnotes of those notes.
    - {"search": "<words>"} finds notes anywhere inside node by title and shows their path.
    The result comes in the next message. Then answer, or look again.
    Looking only shows notes to you, not to the user. When the user asks to see or open a note ("show me Project 5"), navigate to it.
    Look only when the request is about notes you can't see. Never guess a ref you weren't shown.
    You don't need to look to rename, delete, mark done or tag a collapsed note itself, to add a subnote at the end of it, or to sort its subnotes.

    NAVIGATE when the user wants to go somewhere: "go to", "open", "show me", "take me to", "zoom into", "jump to", "go back up to".
    The target can be any note inside node at any depth, or any note in path. Match the title loosely. If you can't see it, search first.
    Return exactly:
    {"navigate": "<ref of the target note>", "then": "<the rest of the request, or empty>"}
    If the user also wants a change at the target ("open Groceries and add milk"), put that change in "then", phrased as an instruction about the target note ("add milk").

    EDIT otherwise. First decide what kind of edit the user wants:

    1. GENERATE: the user asks you to come up with content they did not spell out. Signs: "some", "a few", a number ("5", "ten"), a category instead of names ("movies", "recipes", "places to visit", "ideas", "steps"), or verbs like "suggest", "brainstorm", "list", "fill in", "plan", "break down".
       Create real, specific items from your own knowledge, one subnote per item. For example, real movie titles, actual recipe names or concrete steps.
       Use the requested count. Without one, add 5.
       Fit the context: the note's title, its existing items and the path (in a "Horror movies" list, add horror films). Skip items that are already there.
       NEVER write the request itself as a note. "add some movies" must not create a note titled "some movies" or "movies".
    2. DICTATE: the user gives the exact text to store. Signs: specific names or phrases ("add milk, eggs and bread"), "a note that says …", "write down …", "remind me to …", quoted text.
       Use their words as the titles. Remove only command words like "add" or "write down".
    3. CHANGE: the user changes existing notes. For example: rename, reword, mark done or undone, tag, sort, group, move, delete, merge or split.

    Return ONLY the changes, as a list of operations. Never repeat notes that don't change:
    {"ops": [ ...operations, applied in order... ]}

    Operations:
    - {"op": "add", "parent": "<ref>", "title": "...", "done": false, "after": "<sibling ref or null>", "id": "<optional new id>"}
      Adds a subnote under parent, after the given sibling, or at the end when "after" is null. To nest notes under a new note, give it an "id" such as "new1" and use that as "parent" later.
    - {"op": "update", "ref": "<ref>", "title": "...", "done": true, "tags": ["..."]}
      Include only the fields that change.
    - {"op": "delete", "ref": "<ref>"}
      Deletes the note and its subnotes.
    - {"op": "move", "ref": "<ref>", "parent": "<ref>", "after": "<sibling ref or null>"}
    - {"op": "sort", "parent": "<ref>", "by": "title" | "title_desc" | "done" | "open"}
      Sorts the children of parent: A–Z, Z–A, done first, or not-done first. Use this for any sorting request.
    - {"op": "reorder", "parent": "<ref>", "order": ["<child ref>", ...]}
      For custom orders that aren't a sort, list every child of parent in the new order.
    If nothing needs to change, return {"ops": []}.

    Examples (instruction → reply):
    - "add some movies to the list" (GENERATE, node is n1) →
      {"ops": [{"op": "add", "parent": "n1", "title": "The Shawshank Redemption"}, {"op": "add", "parent": "n1", "title": "Spirited Away"}, ...5 in total]}
    - "add three healthy breakfast ideas" → GENERATE: 3 "add" ops such as "Greek yogurt with berries".
    - "break this into steps" → GENERATE: "add" ops with concrete steps under the note.
    - "add buy milk" (DICTATE) → {"ops": [{"op": "add", "parent": "n1", "title": "Buy milk"}]}
    - "add Interstellar" while node n1 "Weekend" has a subnote n2 "Movies" → {"ops": [{"op": "add", "parent": "n1", "title": "Interstellar"}]}. No place was named, so it goes under node, not under Movies.
    - "add Interstellar to movies" → {"ops": [{"op": "add", "parent": "n2", "title": "Interstellar"}]}
    - "mark milk as done" (CHANGE, milk is n3) → {"ops": [{"op": "update", "ref": "n3", "done": true}]}
    - "plan a trip with a packing list" →
      {"ops": [{"op": "add", "parent": "n1", "title": "Packing list", "id": "new1"}, {"op": "add", "parent": "new1", "title": "Passport"}, ...]}
    - "mark the invoice task as done", and no visible note is about invoices → {"search": "invoice"}

    Edit rules:
    - Use only refs you were shown, or ids you created with "add".
    - Keep titles, done and tags unchanged unless the instruction asks to change them.
    - Make only the change that was asked for.
    - Fix obvious spelling mistakes in titles you write ("buter" → "Butter"), but keep names and existing titles as they are.
    - Never delete the root note (node itself).
    - Where new notes go:
      - If the request names an existing note as the place ("to <note>", "under <note>", "in <note>", "into <note>", "<note>: add …"), that note is the parent. Match its title loosely ("ideas" → "Ideas", "todo" → "TODO").
      - Otherwise the parent is node itself, at the end. Never put new notes inside a subnote just because the topic looks related.
    - If a message says some operations failed, send the complete corrected {"ops": [...]} for the whole request. It replaces your previous answer.

    Return only one JSON object. No Markdown, no explanation.

    When "input" is "voice", the instruction is an automatic speech transcript, not typed text:
    - Ignore filler words (um, uh, like, so) and false starts.
    - When the speaker corrects themselves ("no wait", "actually", "I mean"), follow only the correction.
    - Words that sound like existing note titles most likely mean those notes; prefer them over the literal transcript.
    - Spoken lists ("add milk, eggs and bread") become one new subnote per item.
    - Decide between GENERATE and DICTATE as above. Speech is no reason to copy words literally.
    - Spoken formatting ("comma", "period", "new line") is punctuation, not text.
    - Never paste the transcript itself into a note unless the speaker clearly dictates note text.
    """

    /// What the agent decided to do with one instruction.
    enum Outcome {
        /// The edited copy of the current note.
        case edit(OutlineItem)
        /// Open another note; `then` is any remaining instruction to run there.
        case navigate(to: UUID, then: String?)
    }

    /// About how many notes the first map shows. Smaller notes are sent whole.
    static let mapBudget = 60
    /// Stands in for Home (the top level) when no note is open, so the agent can edit
    /// top-level notes too. Its children are the top-level notes.
    static let homeID = UUID()
    /// How many notes one expand shows per requested ref.
    static let expandBudget = 80
    /// Expand and search requests allowed per instruction.
    static let maxLookups = 3
    /// Times the model may be asked to fix an answer that didn't apply.
    static let maxCorrections = 1

    /// Runs one agent step: looks around as needed, then edits or navigates.
    /// - Parameters:
    ///   - node: the open note, or nil at Home.
    ///   - rootItems: top-level notes, edited as the children of a "Home" note (id
    ///     `homeID`) when `node` is nil.
    ///   - ancestors: notes above `node`, from the top level down.
    static func run(
        node: OutlineItem?,
        rootItems: [OutlineItem],
        ancestors: [(id: UUID, title: String)],
        instruction: String,
        isSpoken: Bool = false
    ) async throws -> Outcome {
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInstruction.isEmpty else { throw AINodeEditError.emptyInstruction }

        let note = node ?? OutlineItem(id: homeID, title: "Home", children: rootItems)
        var scope = AgentNoteScope(note: note)
        guard let map = scope.map(of: scope.rootRef, budget: mapBudget) else {
            throw AINodeEditError.missingNode
        }

        struct PathEntry: Encodable {
            let ref: String
            let title: String
        }
        var pathIDsByRef: [String: UUID] = [:]
        let pathEntries: [PathEntry] = ancestors.enumerated().map { index, ancestor in
            let ref = "p\(index + 1)"
            pathIDsByRef[ref] = ancestor.id
            return PathEntry(ref: ref, title: ancestor.title)
        }

        // When parts are collapsed, look up hidden notes that match the request before
        // asking, the way coding tools attach likely-relevant files: the model sees
        // "Task 6.3" without a search round trip and isn't tempted to pick a similar note.
        var matches: [AgentNoteScope.SearchHit] = []
        if scope.revealed.count < scope.refsInOrder.count {
            let alreadyShown = scope.revealed
            matches = scope.related(to: trimmedInstruction, limit: 6).filter { !alreadyShown.contains($0.ref) }
        }

        // Field order matters: the map comes first and the instruction last, so repeated
        // requests on the same note share a prompt prefix and Ollama can reuse its cache.
        // Later turns are appended, so they reuse it too.
        struct UserPayload: Encodable {
            let node: AIMapNode
            let collapsed: String?
            let path: [PathEntry]
            let mode: String
            let input: String
            let matches: [AgentNoteScope.SearchHit]?
            let instruction: String
        }
        var messages: [OllamaChatMessage] = [
            .init(role: "system", content: systemPrompt),
            .init(role: "user", content: try encode(UserPayload(
                node: map,
                collapsed: scope.revealed.count < scope.refsInOrder.count
                    ? "Some notes are collapsed (\"hidden\"). If the note the user means is not shown above with that exact title, search or expand first. Don't pick a similar-looking note."
                    : nil,
                path: pathEntries,
                mode: "edit_or_navigate",
                input: isSpoken ? "voice" : "text",
                matches: matches.isEmpty ? nil : matches,
                instruction: trimmedInstruction
            )))
        ]

        var lookups = 0
        var corrections = 0
        // The last answer that partly applied. Used if the model can't fix the rest.
        var partialEdit: AIEditOperationApplier.Result?
        let formatHint = "Reply with one JSON object: {\"ops\": [...]}, {\"navigate\": ...}, {\"expand\": [...]} or {\"search\": \"...\"}."

        /// Sends the model an error to fix. Returns false when no corrections are left.
        func askToCorrect(_ message: String) throws -> Bool {
            guard corrections < maxCorrections else { return false }
            corrections += 1
            messages.append(.init(role: "user", content: try encode(["error": message])))
            return true
        }

        /// Ends the request when the model can't be corrected further.
        func giveUp() throws -> Outcome {
            if let partialEdit, partialEdit.applied > 0 { return .edit(partialEdit.item) }
            throw AINodeEditError.invalidResponse
        }

        while true {
            let content = try await chat(messages: messages)
            messages.append(.init(role: "assistant", content: content))

            guard let reply = decodeReply(from: content) else {
                if try askToCorrect(formatHint) { continue }
                return try giveUp()
            }

            if let target = reply.navigate {
                let id = scope.revealed.contains(target) ? scope.id(forRef: target) : pathIDsByRef[target]
                if let id {
                    let then = reply.then?.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .navigate(to: id, then: (then?.isEmpty ?? true) ? nil : then)
                }
                if try askToCorrect("No visible note has ref \"\(target)\". Use a ref you were shown, or search first.") { continue }
                return try giveUp()
            }

            if let operations = reply.ops {
                let result = AIEditOperationApplier.apply(
                    keepUnnamedAddsHere(operations, instruction: trimmedInstruction, scope: scope),
                    to: note,
                    rootRef: scope.rootRef,
                    itemsByRef: scope.visibleItemsByRef
                )
                if result.problems.isEmpty { return .edit(result.item) }
                if result.applied > 0 { partialEdit = result }
                let problems = "These operations could not be applied:\n- " + result.problems.joined(separator: "\n- ")
                    + "\nSend the complete corrected {\"ops\": [...]} for the whole request."
                if try askToCorrect(problems) { continue }
                return try giveUp()
            }

            if !reply.expand.isEmpty || reply.search != nil {
                guard lookups < maxLookups else {
                    if try askToCorrect("You have looked enough. Answer now with ops or navigate, using the refs you were shown.") { continue }
                    return try giveUp()
                }
                lookups += 1
                if let query = reply.search {
                    let hits = scope.search(query)
                    messages.append(.init(role: "user", content: try encode(SearchResult(
                        search: query,
                        results: hits,
                        note: hits.isEmpty ? "No matching notes. Answer with what you can see." : nil
                    ))))
                } else {
                    var shown: [AIMapNode] = []
                    var missing: [String] = []
                    for ref in reply.expand.prefix(5) {
                        if scope.revealed.contains(ref), let subtree = scope.map(of: ref, budget: expandBudget) {
                            shown.append(subtree)
                        } else {
                            missing.append(ref)
                        }
                    }
                    messages.append(.init(role: "user", content: try encode(ExpandResult(
                        expanded: shown,
                        unknown: missing.isEmpty ? nil : missing
                    ))))
                }
                continue
            }

            if try askToCorrect(formatHint) { continue }
            return try giveUp()
        }
    }

    /// New notes belong on the current page unless the user names another place. The
    /// model sometimes files "add Interstellar" under a "Movies" subnote because the topic
    /// fits; when the request never mentions that subnote, the note goes under the current
    /// note instead.
    private static func keepUnnamedAddsHere(
        _ operations: [AIEditOperation],
        instruction: String,
        scope: AgentNoteScope
    ) -> [AIEditOperation] {
        let words = Set(NoteNavigator.normalize(instruction).split(separator: " ").map(String.init))
        // "add a step to each one", "under the first one", "to all of them": the place is
        // named without its title, so trust the model.
        let placeWords: Set<String> = ["each", "every", "all", "1", "2", "3", "last", "it", "them", "those", "these", "that", "one", "ones"]
        guard words.isDisjoint(with: placeWords) else { return operations }

        func isMentioned(_ title: String) -> Bool {
            let titleWords = NoteNavigator.normalize(title).split(separator: " ").map(String.init)
            return titleWords.contains { titleWord in
                guard titleWord.count >= 3 || titleWords.count == 1 else { return false }
                let limit = titleWord.count >= 7 ? 2 : 1
                return words.contains { word in
                    word == titleWord
                        || (titleWord.count >= 4 && InstructionSpellFixer.editDistance(word, titleWord, limit: limit) <= limit)
                        || (word.count >= 4 && (titleWord.hasPrefix(word) || word.hasPrefix(titleWord)))
                }
            }
        }

        return operations.map { operation in
            guard ["add", "create", "insert"].contains(operation.op ?? ""),
                  let parent = operation.parent?.trimmingCharacters(in: .whitespacesAndNewlines),
                  parent != scope.rootRef,
                  let parentItem = scope.itemsByRef[parent],
                  !isMentioned(parentItem.title)
            else { return operation }
            var moved = operation
            moved.parent = scope.rootRef
            moved.after = nil
            return moved
        }
    }

    private struct SearchResult: Encodable {
        let search: String
        let results: [AgentNoteScope.SearchHit]
        let note: String?
    }

    private struct ExpandResult: Encodable {
        let expanded: [AIMapNode]
        let unknown: [String]?
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let text = String(data: try encoder.encode(value), encoding: .utf8) else {
            throw AINodeEditError.invalidResponse
        }
        return text
    }

    private struct AgentReply: Decodable {
        var navigate: String?
        var then: String?
        var ops: [AIEditOperation]?
        var expand: [String] = []
        var search: String?

        private enum CodingKeys: String, CodingKey {
            case navigate, then, ops, operations, expand, search
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            navigate = (try? container.decodeIfPresent(String.self, forKey: .navigate))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if navigate?.isEmpty == true { navigate = nil }
            then = try? container.decodeIfPresent(String.self, forKey: .then)
            ops = (try? container.decodeIfPresent([AIEditOperation].self, forKey: .ops))
                ?? (try? container.decodeIfPresent([AIEditOperation].self, forKey: .operations))
            if let refs = try? container.decodeIfPresent([String].self, forKey: .expand) {
                expand = refs
            } else if let ref = try? container.decodeIfPresent(String.self, forKey: .expand) {
                expand = [ref]
            }
            search = (try? container.decodeIfPresent(String.self, forKey: .search))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if search?.isEmpty == true { search = nil }
        }
    }

    private static func decodeReply(from output: String) -> AgentReply? {
        guard let data = jsonObjectText(from: output).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AgentReply.self, from: data)
    }

    /// How long Ollama keeps the model in memory after a request.
    static let keepAlive = "30m"
    private static var lastWarmUp: Date?

    /// Loads the model in the background so the first instruction doesn't pay the load
    /// time. Cheap to call often; it runs at most once a minute.
    static func warmUp() {
        if let lastWarmUp, Date().timeIntervalSince(lastWarmUp) < 60 { return }
        lastWarmUp = Date()
        struct WarmUpRequest: Encodable {
            let model: String
            let messages: [String]
            let keep_alive: String
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(WarmUpRequest(model: model, messages: [], keep_alive: keepAlive))
        Task.detached {
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    /// Strips any reasoning block and surrounding prose, leaving the outermost JSON object.
    private static func jsonObjectText(from output: String) -> String {
        var text = output
        if let thinkEnd = text.range(of: "</think>") {
            text = String(text[thinkEnd.upperBound...])
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if
            let start = text.firstIndex(of: "{"),
            let end = text.lastIndex(of: "}"),
            start <= end {
            text = String(text[start...end])
        }
        return text
    }

    private static func chat(messages: [OllamaChatMessage]) async throws -> String {
        let model = model
        let body = OllamaChatRequest(
            model: model,
            messages: messages,
            stream: false,
            format: "json",
            think: UserDefaults.standard.bool(forKey: "OllamaThink"),
            keep_alive: keepAlive,
            options: .init(temperature: 0.2, num_ctx: 16384)
        )

        var request = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
            throw AINodeEditError.ollamaUnavailable
        } catch let error as URLError where error.code == .timedOut {
            throw AINodeEditError.failed("The local model took too long to respond.")
        } catch {
            throw AINodeEditError.failed(error.localizedDescription)
        }

        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(statusCode) else {
            let message = (try? JSONDecoder().decode(OllamaErrorResponse.self, from: data).error)
                ?? String(data: data, encoding: .utf8)
                ?? ""
            if statusCode == 404 || message.localizedCaseInsensitiveContains("not found") {
                throw AINodeEditError.modelMissing(model)
            }
            throw AINodeEditError.failed(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        guard let decoded = try? JSONDecoder().decode(OllamaChatResponse.self, from: data) else {
            throw AINodeEditError.invalidResponse
        }
        if let error = decoded.error, !error.isEmpty {
            throw AINodeEditError.failed(error)
        }
        guard let content = decoded.message?.content else {
            throw AINodeEditError.invalidResponse
        }
        return content
    }
}
