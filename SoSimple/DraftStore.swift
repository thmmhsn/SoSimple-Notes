//
//  DraftsPanel.swift
//  SoSimple
//
//  Drafts storage, the path picker and the Drafts settings. Drafts are thoughts captured
//  without going to the right place in the outline first; see DraftsPage.swift.
//

import AVFoundation
import AppKit
import Combine
import SwiftUI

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

// MARK: - Path picker

enum DraftPathChoice {
    case header(UUID)
    case topLevel
    case newHeader(parentID: UUID?, title: String)
}

struct DraftPathPicker: View {
    let headers: [DraftHeader]
    @State var initialQuery: String
    let onChoose: (DraftPathChoice) -> Void
    @FocusState private var isSearchFocused: Bool

    private var query: String { initialQuery }

    private var results: [DraftHeader] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return Array(headers.prefix(200)) }
        return DraftHeaderIndex.rank(trimmed, in: headers, limit: 40).map(\.header)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Search headers, e.g. “acme todo”", text: $initialQuery)
                .textFieldStyle(.roundedBorder)
                .focused($isSearchFocused)
                .padding(10)
                .onSubmit {
                    if let first = results.first { onChoose(.header(first.id)) }
                }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if query.trimmingCharacters(in: .whitespaces).isEmpty {
                        row(title: "Top level", subtitle: nil, systemImage: "house") { onChoose(.topLevel) }
                    }
                    ForEach(results) { header in
                        row(
                            title: header.title,
                            subtitle: header.path.dropLast().joined(separator: " › "),
                            systemImage: "folder"
                        ) {
                            onChoose(.header(header.id))
                        }
                    }
                    let newTitle = query.trimmingCharacters(in: .whitespaces)
                    if !newTitle.isEmpty {
                        Divider().padding(.vertical, 4)
                        row(title: "New top-level header “\(newTitle)”", subtitle: nil, systemImage: "plus") {
                            onChoose(.newHeader(parentID: nil, title: newTitle))
                        }
                        if results.isEmpty {
                            Text("No header matches. Create one, or search with other words.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: 280)
        }
        .frame(width: 320)
        .onAppear { isSearchFocused = true }
    }

    private func row(title: String, subtitle: String?, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(DraftPickerRowStyle())
    }
}

private struct DraftPickerRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        DraftPickerRow(configuration: configuration)
    }

    private struct DraftPickerRow: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .background(Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovering ? 0.07 : 0)))
                .onHover { isHovering = $0 }
        }
    }
}

// MARK: - Settings

extension Notification.Name {
    static let openAIKeyChanged = Notification.Name("SoSimpleOpenAIKeyChanged")
}

struct DraftsSettingsView: View {
    @State private var keyInput = ""
    @State private var hasSavedKey = OpenAIKeychain.read() != nil
    @State private var keyStatus: String?
    @State private var keyStatusIsError = false
    @State private var isChecking = false
    @AppStorage(OpenAISettings.transcriptionModelKey) private var transcriptionModel = ""
    @AppStorage(OpenAISettings.routingModelKey) private var routingModel = ""

    private var usesEnvironmentKey: Bool {
        !hasSavedKey && OpenAISettings.apiKey != nil
    }

    var body: some View {
        Form {
            Section {
                if hasSavedKey {
                    LabeledContent("API key") {
                        HStack(spacing: 8) {
                            Circle().fill(.green).frame(width: 8, height: 8)
                            Text("Saved in Keychain")
                            Button("Check") { check() }
                                .disabled(isChecking)
                            Button("Remove", role: .destructive) { removeKey() }
                        }
                    }
                } else {
                    SecureField("API key", text: $keyInput, prompt: Text("sk-…"))
                        .onSubmit { saveKey() }
                    HStack {
                        if usesEnvironmentKey {
                            Text("Using OPENAI_API_KEY from the environment.")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Save Key") { saveKey() }
                            .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isChecking)
                    }
                }
                if isChecking {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking key…").foregroundStyle(.secondary)
                    }
                } else if let keyStatus {
                    Text(keyStatus)
                        .foregroundStyle(keyStatusIsError ? .red : .secondary)
                }
            } header: {
                Text("OpenAI")
            } footer: {
                Text("Drafts sends your recording to OpenAI to transcribe it, and the draft text plus your header titles to pick where it goes. Get a key at platform.openai.com. The key is stored in your Mac's Keychain.")
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("Transcription", text: $transcriptionModel, prompt: Text(OpenAISettings.defaultTranscriptionModel))
                TextField("Sorting", text: $routingModel, prompt: Text(OpenAISettings.defaultRoutingModel))
            } header: {
                Text("Models")
            } footer: {
                Text("Sorting uses a small, fast model with function calls. Leave empty for the defaults.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 360)
    }

    private func saveKey() {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard OpenAIKeychain.save(key) else {
            keyStatus = "Couldn't save the key to the Keychain."
            keyStatusIsError = true
            return
        }
        keyInput = ""
        hasSavedKey = true
        NotificationCenter.default.post(name: .openAIKeyChanged, object: nil)
        check()
    }

    private func removeKey() {
        OpenAIKeychain.delete()
        hasSavedKey = false
        keyStatus = nil
        NotificationCenter.default.post(name: .openAIKeyChanged, object: nil)
    }

    private func check() {
        isChecking = true
        keyStatus = nil
        Task {
            do {
                try await OpenAIClient.verifyKey()
                keyStatus = "The key works."
                keyStatusIsError = false
            } catch {
                keyStatus = error.localizedDescription
                keyStatusIsError = true
            }
            isChecking = false
        }
    }
}
