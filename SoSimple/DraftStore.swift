//
//  DraftStore.swift
//  SoSimple
//
//  Draft storage, shared by the Mac and iPhone apps. Drafts are thoughts captured
//  without going to the right place in the outline first.
//

import Combine
import Foundation

// MARK: - Drafts

struct NoteDraft: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    /// The header to file under; nil with `isUnfiled == false` means the top level.
    var headerID: UUID?
    /// A new header to create under `headerID` when pushing.
    var newHeader: String?
    /// No place decided yet; the user has to pick one before pushing.
    var isUnfiled = false
    /// Still being transcribed or sorted.
    var isSorting = false
    /// Why the draft wasn't sorted automatically, if it wasn't.
    var notice: String?
    var createdAt = Date()
    /// Subnotes added while brainstorming inside the draft; pushed along with it.
    var bullets: [DraftBullet] = []

    init(
        id: UUID = UUID(),
        text: String,
        headerID: UUID? = nil,
        newHeader: String? = nil,
        isUnfiled: Bool = false,
        isSorting: Bool = false,
        notice: String? = nil,
        createdAt: Date = Date(),
        bullets: [DraftBullet] = []
    ) {
        self.id = id
        self.text = text
        self.headerID = headerID
        self.newHeader = newHeader
        self.isUnfiled = isUnfiled
        self.isSorting = isSorting
        self.notice = notice
        self.createdAt = createdAt
        self.bullets = bullets
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, headerID, newHeader, isUnfiled, isSorting, notice, createdAt, bullets
    }

    // Drafts saved before bullets existed still load.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        headerID = try container.decodeIfPresent(UUID.self, forKey: .headerID)
        newHeader = try container.decodeIfPresent(String.self, forKey: .newHeader)
        isUnfiled = try container.decodeIfPresent(Bool.self, forKey: .isUnfiled) ?? false
        isSorting = try container.decodeIfPresent(Bool.self, forKey: .isSorting) ?? false
        notice = try container.decodeIfPresent(String.self, forKey: .notice)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        bullets = try container.decodeIfPresent([DraftBullet].self, forKey: .bullets) ?? []
    }

    /// Bullet count at every depth.
    var bulletCount: Int { bullets.reduce(0) { $0 + 1 + $1.descendantCount } }
}

/// A subnote inside a draft. Bullets nest like notes.
struct DraftBullet: Identifiable, Codable, Equatable {
    var id = UUID()
    var text: String
    var children: [DraftBullet] = []
    /// Audio for this bullet is still being transcribed.
    var isTranscribing = false

    var descendantCount: Int { children.reduce(0) { $0 + 1 + $1.descendantCount } }

    var outlineItem: OutlineItem {
        OutlineItem(title: text, children: children.filter { !$0.isTranscribing }.map(\.outlineItem))
    }

    private enum CodingKeys: String, CodingKey { case id, text, children }

    init(id: UUID = UUID(), text: String, children: [DraftBullet] = [], isTranscribing: Bool = false) {
        self.id = id
        self.text = text
        self.children = children
        self.isTranscribing = isTranscribing
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        children = try container.decodeIfPresent([DraftBullet].self, forKey: .children) ?? []
    }
}

/// Where you are inside a draft: the draft, then the bullets opened from the top down.
/// An empty `bulletPath` means the draft itself.
struct DraftFocus: Hashable {
    var draftID: UUID
    var bulletPath: [UUID] = []

    func opening(_ bulletID: UUID) -> DraftFocus {
        DraftFocus(draftID: draftID, bulletPath: bulletPath + [bulletID])
    }

    /// The focus one level up, or nil at the draft itself.
    var parent: DraftFocus? {
        bulletPath.isEmpty ? nil : DraftFocus(draftID: draftID, bulletPath: Array(bulletPath.dropLast()))
    }
}

@MainActor
final class DraftStore: ObservableObject {
    static let shared = DraftStore()
    /// Text of a placeholder whose audio is still being transcribed.
    static let transcribingText = "Transcribing…"

    @Published private(set) var drafts: [NoteDraft] = [] {
        didSet { save() }
    }

    private let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let folder = support.appendingPathComponent("Subnote", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.fileURL = folder.appendingPathComponent("Drafts.json")
        }
        if let data = try? Data(contentsOf: self.fileURL),
           let saved = try? JSONDecoder().decode([NoteDraft].self, from: data) {
            // A sort that was running when the app quit won't finish; let the user file it.
            drafts = saved.filter { $0.text != Self.transcribingText }.map { draft in
                var draft = draft
                draft.bullets = Self.removingPlaceholders(draft.bullets)
                if draft.isSorting {
                    draft.isSorting = false
                    if draft.headerID == nil && draft.newHeader == nil { draft.isUnfiled = true }
                }
                return draft
            }
        }
    }

    private static func removingPlaceholders(_ bullets: [DraftBullet]) -> [DraftBullet] {
        bullets.filter { $0.text != transcribingText }.map { bullet in
            var bullet = bullet
            bullet.children = removingPlaceholders(bullet.children)
            return bullet
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func draft(_ id: UUID) -> NoteDraft? {
        drafts.first { $0.id == id }
    }

    func update(_ id: UUID, _ change: (inout NoteDraft) -> Void) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        change(&drafts[index])
    }

    func remove(_ id: UUID) {
        drafts.removeAll { $0.id == id }
    }

    // MARK: Bullets

    /// Changes the bullet list at `focus` (the draft's bullets, or an opened bullet's
    /// children). Returns false when the draft or a bullet on the path is gone.
    @discardableResult
    func updateBullets(at focus: DraftFocus, _ change: (inout [DraftBullet]) -> Void) -> Bool {
        guard let index = drafts.firstIndex(where: { $0.id == focus.draftID }) else { return false }
        func descend(_ list: inout [DraftBullet], _ path: ArraySlice<UUID>) -> Bool {
            guard let first = path.first else {
                change(&list)
                return true
            }
            guard let position = list.firstIndex(where: { $0.id == first }) else { return false }
            return descend(&list[position].children, path.dropFirst())
        }
        return descend(&drafts[index].bullets, focus.bulletPath[...])
    }

    /// The bullets shown at `focus`, or nil when it no longer exists.
    func bullets(at focus: DraftFocus) -> [DraftBullet]? {
        guard var list = draft(focus.draftID)?.bullets else { return nil }
        for id in focus.bulletPath {
            guard let bullet = list.first(where: { $0.id == id }) else { return nil }
            list = bullet.children
        }
        return list
    }

    /// The opened bullet at the end of `focus.bulletPath`.
    func bullet(at focus: DraftFocus) -> DraftBullet? {
        guard let last = focus.bulletPath.last, let parent = focus.parent else { return nil }
        return bullets(at: parent)?.first { $0.id == last }
    }

    /// Texts from the draft down to the opened bullet, for breadcrumbs.
    func titles(for focus: DraftFocus) -> [String] {
        guard let draft = draft(focus.draftID) else { return [] }
        var titles = [draft.text]
        var list = draft.bullets
        for id in focus.bulletPath {
            guard let bullet = list.first(where: { $0.id == id }) else { break }
            titles.append(bullet.text)
            list = bullet.children
        }
        return titles
    }

    /// Changes the text of whatever `focus` points at: the draft or an opened bullet.
    func setTitle(_ text: String, at focus: DraftFocus) {
        guard let parent = focus.parent, let last = focus.bulletPath.last else {
            update(focus.draftID) { $0.text = text }
            return
        }
        updateBullets(at: parent) { list in
            if let index = list.firstIndex(where: { $0.id == last }) { list[index].text = text }
        }
    }

    /// An empty draft to type into; it is sorted once it has text.
    func addDraft() -> UUID {
        let draft = NoteDraft(text: "", isUnfiled: true)
        drafts.append(draft)
        return draft.id
    }

    /// Inserts a bullet after `siblingID` (at the start when nil).
    @discardableResult
    func insertBullet(_ text: String, after siblingID: UUID?, at focus: DraftFocus) -> UUID? {
        let bullet = DraftBullet(text: text)
        let inserted = updateBullets(at: focus) { list in
            if let siblingID, let index = list.firstIndex(where: { $0.id == siblingID }) {
                list.insert(bullet, at: index + 1)
            } else {
                list.insert(bullet, at: 0)
            }
        }
        return inserted ? bullet.id : nil
    }

    @discardableResult
    func addBullet(_ text: String, at focus: DraftFocus, isTranscribing: Bool = false) -> UUID? {
        let bullet = DraftBullet(text: text, isTranscribing: isTranscribing)
        return updateBullets(at: focus) { $0.append(bullet) } ? bullet.id : nil
    }

    func setBulletText(_ id: UUID, at focus: DraftFocus, to text: String, isTranscribing: Bool = false) {
        updateBullets(at: focus) { list in
            guard let index = list.firstIndex(where: { $0.id == id }) else { return }
            list[index].text = text
            list[index].isTranscribing = isTranscribing
        }
    }

    func removeBullet(_ id: UUID, at focus: DraftFocus) {
        updateBullets(at: focus) { $0.removeAll { $0.id == id } }
    }

    /// Adds a placeholder shown while audio is transcribed.
    func addPlaceholder(_ text: String) -> UUID {
        let draft = NoteDraft(text: text, isSorting: true)
        drafts.append(draft)
        return draft.id
    }

    /// Sorts `text` into one or more drafts. Replaces `placeholderID` when given.
    func submit(_ text: String, replacing placeholderID: UUID? = nil, headers: [DraftHeader], currentID: UUID?) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if let placeholderID { remove(placeholderID) }
            return
        }
        let id = placeholderID ?? addPlaceholder(trimmed)
        update(id) {
            $0.text = trimmed
            $0.isSorting = true
        }

        var notice: String?
        var routes: [DraftRoute]
        if OpenAISettings.hasAPIKey {
            do {
                routes = try await DraftRouter.route(trimmed, headers: headers, currentID: currentID)
            } catch {
                notice = error.localizedDescription
                routes = [DraftHeaderIndex.localRoute(trimmed, headers: headers)]
            }
        } else {
            routes = [DraftHeaderIndex.localRoute(trimmed, headers: headers)]
        }
        if routes.isEmpty { routes = [DraftRoute(text: trimmed, isUnfiled: true)] }

        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return } // deleted meanwhile
        let createdAt = drafts[index].createdAt
        let bullets = drafts[index].bullets
        let replacements = routes.enumerated().map { offset, route in
            NoteDraft(
                id: offset == 0 ? id : UUID(),
                text: route.text,
                headerID: route.headerID,
                newHeader: route.newHeader,
                isUnfiled: route.isUnfiled,
                notice: notice,
                createdAt: createdAt,
                // Bullets added while it was being sorted stay with the first note.
                bullets: offset == 0 ? bullets : []
            )
        }
        drafts.replaceSubrange(index...index, with: replacements)
    }
}

extension DraftStore {
    /// Transcribes a recording and sorts the text into drafts. The audio file is deleted
    /// afterwards. Returns an error message to show, if any.
    func transcribeAndSubmit(_ url: URL, headers: [DraftHeader], currentID: UUID?) async -> String? {
        let placeholderID = addPlaceholder(Self.transcribingText)
        defer { try? FileManager.default.removeItem(at: url) }
        // Header titles help the transcriber spell names the way the outline does.
        let vocabulary = Array(Set(headers.map(\.title))).sorted().prefix(80).joined(separator: ", ")
        do {
            let text = try await OpenAIClient.transcribe(
                fileURL: url,
                prompt: vocabulary.isEmpty ? nil : "Quick notes filed under headers such as: \(vocabulary)."
            )
            guard !text.isEmpty else {
                remove(placeholderID)
                return nil
            }
            await submit(text, replacing: placeholderID, headers: headers, currentID: currentID)
            return nil
        } catch {
            remove(placeholderID)
            return error.localizedDescription
        }
    }

    /// Transcribes a recording into a new bullet at `focus` (no sorting: it belongs to the
    /// open draft). Returns an error message to show, if any.
    func transcribeIntoBullet(_ url: URL, at focus: DraftFocus, headers: [DraftHeader]) async -> String? {
        defer { try? FileManager.default.removeItem(at: url) }
        guard let placeholderID = addBullet(Self.transcribingText, at: focus, isTranscribing: true) else { return nil }
        // The draft's own words help the transcriber with names used in this brainstorm.
        let context = titles(for: focus).joined(separator: " › ")
        let vocabulary = Array(Set(headers.map(\.title))).sorted().prefix(60).joined(separator: ", ")
        do {
            let text = try await OpenAIClient.transcribe(
                fileURL: url,
                prompt: "Brainstorm bullets about: \(context). Names that may come up: \(vocabulary)."
            )
            let cleaned = Self.cleanBullet(text)
            if cleaned.isEmpty {
                removeBullet(placeholderID, at: focus)
            } else {
                setBulletText(placeholderID, at: focus, to: cleaned)
            }
            return nil
        } catch {
            removeBullet(placeholderID, at: focus)
            return error.localizedDescription
        }
    }

    /// Dictated bullets: no trailing period on a single sentence, capitalized.
    static func cleanBullet(_ text: String) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasSuffix("."), !cleaned.dropLast().contains(".") { cleaned.removeLast() }
        return cleaned.prefix(1).uppercased() + cleaned.dropFirst()
    }

    /// Pushes a draft with `insert` (the outline store's `pushDraft`) and removes it.
    /// Extra lines become subnotes of the first. Returns the pushed title and the note it
    /// landed in, or nil when it couldn't be pushed (the draft then explains why).
    func push(
        _ draft: NoteDraft,
        using insert: (OutlineItem, UUID?, String?) -> Result<UUID?, Error>
    ) -> (title: String, landedIn: UUID?, noteID: UUID)? {
        guard !draft.isSorting, !draft.isUnfiled else { return nil }
        let lines = draft.text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let title = lines.first else {
            update(draft.id) { $0.notice = "The draft is empty." }
            return nil
        }
        // Extra lines, then the brainstormed bullets, become subnotes.
        let note = OutlineItem(
            title: title,
            children: lines.dropFirst().map { OutlineItem(title: $0) }
                + draft.bullets
                    .filter { !$0.isTranscribing && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
                    .map(\.outlineItem)
        )
        switch insert(note, draft.headerID, draft.newHeader) {
        case .success(let landedIn):
            remove(draft.id)
            return (title, landedIn, note.id)
        case .failure:
            update(draft.id) {
                $0.headerID = nil
                $0.isUnfiled = true
                $0.notice = "That place no longer exists. Pick another one."
            }
            return nil
        }
    }
}

extension Notification.Name {
    static let openAIKeyChanged = Notification.Name("SoSimpleOpenAIKeyChanged")
}
