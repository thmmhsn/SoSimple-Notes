//
//  DraftsPanel.swift
//  SoSimple
//
//  Drafts: capture first, file later. Speak (or type) a thought without going to the
//  right place in the outline. OpenAI transcribes it, a fast model picks the header it
//  belongs under, and it waits here as a draft. Check the text and the path, change
//  either, then push it into the outline; pushed drafts disappear.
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
            drafts = saved.map { draft in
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
        drafts.insert(draft, at: 0)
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

// MARK: - Recording

/// Records the microphone to a small AAC file for OpenAI transcription.
@MainActor
final class DraftRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var level: Float = 0
    @Published private(set) var elapsed: TimeInterval = 0

    private var recorder: AVAudioRecorder?
    private var meterTimer: Timer?
    private var fileURL: URL?

    func start() async throws {
        guard !isRecording else { return }
        try await Self.ensureMicrophoneAccess()

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("subnote-draft-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record() else { throw VoiceInstructionError.noMicrophone }
        self.recorder = recorder
        fileURL = url
        isRecording = true
        elapsed = 0
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMeter() }
        }
    }

    private func updateMeter() {
        guard let recorder, recorder.isRecording else { return }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0) // -160…0 dB
        level = max(0, min(1, (power + 50) / 50))
        elapsed = recorder.currentTime
    }

    /// Stops and returns the recording, or nil when it was too short to hold speech.
    func stop() -> URL? {
        guard let recorder else { return nil }
        let duration = recorder.currentTime
        recorder.stop()
        tearDown()
        guard duration >= 0.4 else {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            return nil
        }
        return fileURL
    }

    func cancel() {
        recorder?.stop()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        tearDown()
    }

    private func tearDown() {
        meterTimer?.invalidate()
        meterTimer = nil
        recorder = nil
        isRecording = false
        level = 0
    }

    private static func ensureMicrophoneAccess() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            if await AVCaptureDevice.requestAccess(for: .audio) { return }
            throw VoiceInstructionError.microphoneDenied
        default:
            throw VoiceInstructionError.microphoneDenied
        }
    }
}

// MARK: - Panel

struct DraftsPanel: View {
    @ObservedObject var store: OutlineStore
    /// The note open in the active pane; only used to break ties between same-named headers.
    let currentItemID: UUID?
    let onOpenItem: (UUID) -> Void
    /// The Tasks | Drafts switcher, shown in place of the title.
    var tabSwitcher: AnyView? = nil

    @ObservedObject private var drafts = DraftStore.shared
    @StateObject private var recorder = DraftRecorder()
    @State private var typedDraft = ""
    @State private var isTranscribing = false
    @State private var errorMessage: String?
    @State private var showsMicrophoneSettings = false
    @State private var lastPushed: (title: String, id: UUID?)?
    @State private var hasAPIKey = OpenAISettings.hasAPIKey

    var body: some View {
        let headers = DraftHeaderIndex.headers(in: store.items)
        VStack(alignment: .leading, spacing: 0) {
            header
            capture(headers: headers)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            if let errorMessage {
                message(errorMessage, color: .red) {
                    if showsMicrophoneSettings {
                        Button("Open Microphone Settings…") { VoiceInstructionError.openMicrophoneSettings() }
                            .controlSize(.small)
                    }
                }
            } else if let lastPushed {
                message("Pushed “\(lastPushed.title)”", color: .secondary) {
                    if let id = lastPushed.id {
                        Button("Show") { onOpenItem(id) }
                            .controlSize(.small)
                    }
                }
            }
            Divider()
            if drafts.drafts.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(drafts.drafts) { draft in
                            DraftCard(
                                draft: draft,
                                store: store,
                                headers: headers,
                                onPush: { push(draft) },
                                onDelete: { drafts.remove(draft.id) }
                            )
                        }
                    }
                    .padding(12)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAPIKey = OpenAISettings.hasAPIKey
        }
        .onReceive(NotificationCenter.default.publisher(for: .openAIKeyChanged)) { _ in
            hasAPIKey = OpenAISettings.hasAPIKey
        }
        .surfaceBackground(.tasks)
        .onDisappear { recorder.cancel() }
    }

    private var readyCount: Int {
        drafts.drafts.filter { !$0.isSorting && !$0.isUnfiled }.count
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let tabSwitcher {
                tabSwitcher
            } else {
                Text("Drafts")
                    .font(.system(size: 13, weight: .semibold))
            }
            Spacer()
            if readyCount > 1 {
                Button("Push All") { pushAll() }
                    .controlSize(.small)
                    .help("Push every draft that has a path")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private func capture(headers: [DraftHeader]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                toggleRecording(headers: headers)
            } label: {
                HStack(spacing: 8) {
                    if isTranscribing {
                        ProgressView().controlSize(.small)
                        Text("Transcribing…")
                    } else if recorder.isRecording {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(.red)
                            .scaleEffect(1 + CGFloat(recorder.level) * 0.25)
                        Text("Stop · \(Self.format(recorder.elapsed))")
                            .monospacedDigit()
                    } else {
                        Image(systemName: "mic.fill")
                        Text("Speak a Draft")
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(isTranscribing || !hasAPIKey)
            .help(hasAPIKey ? "Record a note; it's transcribed and sorted into the right place" : "Add an OpenAI API key in Settings to use voice drafts")

            if !hasAPIKey {
                HStack(spacing: 6) {
                    Text("Voice drafts need an OpenAI API key.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    SettingsLink {
                        Text("Add Key…")
                    }
                    .controlSize(.small)
                }
            }

            TextField("Or type a draft, e.g. “website todo: fix footer”", text: $typedDraft, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .onSubmit { submitTyped(headers: headers) }
        }
    }

    private func message<Actions: View>(_ text: String, color: Color, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
                actions()
            }
            .font(.system(size: 11, weight: .medium))
            Spacer(minLength: 4)
            Button {
                errorMessage = nil
                lastPushed = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 24))
                .foregroundStyle(.tertiary)
            Text("No drafts")
                .font(.system(size: 13, weight: .medium))
            Text("Say where it goes and what it is, like “Acme website todo, fix the footer” or “app idea: offline mode”. Check it here, then push it into place.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func format(_ time: TimeInterval) -> String {
        let seconds = Int(time)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: Actions

    private func submitTyped(headers: [DraftHeader]) {
        let text = typedDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedDraft = ""
        errorMessage = nil
        let currentID = currentItemID
        Task { await drafts.submit(text, headers: headers, currentID: currentID) }
    }

    private func toggleRecording(headers: [DraftHeader]) {
        errorMessage = nil
        showsMicrophoneSettings = false
        if recorder.isRecording {
            guard let url = recorder.stop() else { return }
            transcribe(url, headers: headers)
        } else {
            Task {
                do {
                    try await recorder.start()
                } catch {
                    errorMessage = error.localizedDescription
                    showsMicrophoneSettings = (error as? VoiceInstructionError) == .microphoneDenied
                }
            }
        }
    }

    private func transcribe(_ url: URL, headers: [DraftHeader]) {
        isTranscribing = true
        let placeholderID = drafts.addPlaceholder("Transcribing…")
        let currentID = currentItemID
        // Header titles help the transcriber spell names the way the outline does.
        let vocabulary = Array(Set(headers.map(\.title))).sorted().prefix(80).joined(separator: ", ")
        Task {
            defer {
                isTranscribing = false
                try? FileManager.default.removeItem(at: url)
            }
            do {
                let text = try await OpenAIClient.transcribe(
                    fileURL: url,
                    prompt: vocabulary.isEmpty ? nil : "Quick notes filed under headers such as: \(vocabulary)."
                )
                guard !text.isEmpty else {
                    drafts.remove(placeholderID)
                    errorMessage = "No speech was heard."
                    return
                }
                isTranscribing = false
                await drafts.submit(text, replacing: placeholderID, headers: headers, currentID: currentID)
            } catch {
                drafts.remove(placeholderID)
                errorMessage = error.localizedDescription
            }
        }
    }

    private func push(_ draft: NoteDraft) {
        guard let landed = pushToOutline(draft) else { return }
        lastPushed = landed
        errorMessage = nil
    }

    private func pushAll() {
        var pushed = 0
        var last: (title: String, id: UUID?)?
        for draft in drafts.drafts where !draft.isSorting && !draft.isUnfiled {
            if let landed = pushToOutline(draft) {
                pushed += 1
                last = landed
            }
        }
        if pushed == 1 { lastPushed = last } else if pushed > 1 { lastPushed = ("\(pushed) drafts", nil) }
    }

    /// Pushes one draft and removes it. Returns what to show, or nil when it couldn't be pushed.
    private func pushToOutline(_ draft: NoteDraft) -> (title: String, id: UUID?)? {
        guard !draft.isSorting, !draft.isUnfiled else { return nil }
        let lines = draft.text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let title = lines.first else {
            drafts.update(draft.id) { $0.notice = "The draft is empty." }
            return nil
        }
        // Extra lines become subnotes of the first.
        let note = OutlineItem(title: title, children: lines.dropFirst().map { OutlineItem(title: $0) })
        switch store.pushDraft(note, under: draft.headerID, newHeader: draft.newHeader) {
        case .success(let landedIn):
            drafts.remove(draft.id)
            store.flashHighlight([note.id])
            return (title, landedIn)
        case .failure:
            drafts.update(draft.id) {
                $0.headerID = nil
                $0.isUnfiled = true
                $0.notice = "That place no longer exists. Pick another one."
            }
            return nil
        }
    }
}

// MARK: - Sidebar tabs

enum RightSidebarTab: String {
    case tasks
    case drafts
}

/// "Tasks | Drafts" at the top of the right sidebar. Drafts shows how many are waiting.
struct RightSidebarTabSwitcher: View {
    @Binding var selection: RightSidebarTab
    @ObservedObject private var drafts = DraftStore.shared

    var body: some View {
        HStack(spacing: 2) {
            tab("Tasks", .tasks, help: "Tasks (⌘I hides the sidebar)")
            tab(drafts.drafts.isEmpty ? "Drafts" : "Drafts \(drafts.drafts.count)", .drafts, help: "Drafts (⇧⌘D)")
        }
    }

    private func tab(_ title: String, _ value: RightSidebarTab, help: String) -> some View {
        let isSelected = selection == value
        return Button {
            selection = value
        } label: {
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(isSelected ? 0.09 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Card

private struct DraftCard: View {
    let draft: NoteDraft
    @ObservedObject var store: OutlineStore
    let headers: [DraftHeader]
    let onPush: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @State private var isPickingPath = false
    @State private var isHovering = false
    @Environment(\.colorScheme) private var colorScheme

    private var text: Binding<String> {
        Binding(
            get: { drafts.draft(draft.id)?.text ?? draft.text },
            set: { value in drafts.update(draft.id) { $0.text = value } }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if draft.isSorting {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(draft.text == "Transcribing…" ? "Transcribing…" : "Sorting…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                if draft.text != "Transcribing…" {
                    Text(draft.text)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            } else {
                pathButton
                TextField("Note", text: text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...8)
                if let notice = draft.notice {
                    Text(notice)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Text(draft.createdAt, style: .time)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Discard draft")
                    Button(action: onPush) {
                        Label("Push", systemImage: "arrow.up.right")
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.isUnfiled || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(draft.isUnfiled ? "Pick where this goes first" : "Add it to the outline and remove the draft")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(isHovering ? 0.14 : 0.07), lineWidth: 1)
        )
        .onHover { isHovering = $0 }
    }

    private var pathSegments: [String] {
        var segments: [String] = []
        if let headerID = draft.headerID {
            let path = store.path(for: headerID)
            segments = path.isEmpty ? ["Missing note"] : path
        } else {
            segments = ["Top level"]
        }
        return segments
    }

    private var pathButton: some View {
        HStack(spacing: 4) {
            Button {
                isPickingPath = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: draft.isUnfiled ? "questionmark.folder" : "folder")
                    if draft.isUnfiled {
                        Text("Choose where this goes…")
                    } else {
                        Text(pathSegments.joined(separator: " › "))
                            .lineLimit(1)
                            .truncationMode(.head)
                        if let newHeader = draft.newHeader {
                            Text("›")
                            Text("+ \(newHeader)")
                                .foregroundStyle(Color.accentColor)
                                .help("A new header that will be created when you push")
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Change where this draft goes")
            .popover(isPresented: $isPickingPath, arrowEdge: .bottom) {
                DraftPathPicker(headers: headers, initialQuery: "") { choice in
                    drafts.update(draft.id) { value in
                        switch choice {
                        case .header(let id):
                            value.headerID = id
                            value.newHeader = nil
                        case .topLevel:
                            value.headerID = nil
                            value.newHeader = nil
                        case .newHeader(let parentID, let title):
                            value.headerID = parentID
                            value.newHeader = title
                        }
                        value.isUnfiled = false
                        value.notice = nil
                    }
                    isPickingPath = false
                }
            }

            if draft.newHeader != nil {
                Button {
                    drafts.update(draft.id) { $0.newHeader = nil }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Don't create a new header; file it directly in \(pathSegments.last ?? "this note")")
            }
        }
    }
}

// MARK: - Path picker

private enum DraftPathChoice {
    case header(UUID)
    case topLevel
    case newHeader(parentID: UUID?, title: String)
}

private struct DraftPathPicker: View {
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
