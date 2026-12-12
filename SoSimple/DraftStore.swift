//
//  DraftsPanel.swift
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
                if draft.isSorting {
                    draft.isSorting = false
                    if draft.headerID == nil && draft.newHeader == nil { draft.isUnfiled = true }
                }
                return draft
            }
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
        let replacements = routes.enumerated().map { offset, route in
            NoteDraft(
                id: offset == 0 ? id : UUID(),
                text: route.text,
                headerID: route.headerID,
                newHeader: route.newHeader,
                isUnfiled: route.isUnfiled,
                notice: notice,
                createdAt: createdAt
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
        let note = OutlineItem(title: title, children: lines.dropFirst().map { OutlineItem(title: $0) })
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
