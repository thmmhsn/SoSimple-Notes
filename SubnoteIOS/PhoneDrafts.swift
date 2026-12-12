//
//  PhoneDrafts.swift
//  Subnote iOS
//
//  The Drafts tab: capture first, file later. While the tab is showing the microphone
//  is always listening; every pause turns what you said into a draft, transcribed by
//  OpenAI and sorted under the right note by a fast model. Check the text and the
//  place, then push it into the outline; pushed drafts disappear.
//

import SwiftUI
import UIKit

private struct DraftPickTarget: Identifiable {
    let id: UUID
}

struct PhoneDraftsView: View {
    @ObservedObject var store: OutlineStore
    /// The Drafts tab is selected; the microphone only listens then.
    let isActive: Bool
    let onOpenItem: (UUID) -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @StateObject private var listener = DraftListener()
    @Environment(\.scenePhase) private var scenePhase
    @State private var isMuted = false
    @State private var hasAPIKey = OpenAISettings.hasAPIKey
    @State private var typedDraft = ""
    @State private var errorMessage: String?
    @State private var lastPushed: (title: String, id: UUID?)?
    @State private var pickTarget: DraftPickTarget?
    @State private var isSettingsPresented = false
    /// Drafts and bullets opened, top down. Speech and typing go into the last one.
    @State private var navigationPath: [DraftFocus] = []
    @FocusState private var isTypingFocused: Bool

    private var readyDrafts: [NoteDraft] {
        drafts.drafts.filter { !$0.isSorting && !$0.isUnfiled }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            List {
                notices
                if drafts.drafts.isEmpty {
                    ContentUnavailableView(
                        "No Drafts",
                        systemImage: "waveform",
                        description: Text(hasAPIKey
                            ? "Just talk. Each pause becomes a draft, sorted under the right note: “Acme website todo, fix the footer”."
                            : "Type a draft below, like “website todo: fix the footer”. Add an OpenAI key in settings to dictate.")
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(drafts.drafts) { draft in
                        PhoneDraftRow(
                            draft: draft,
                            store: store,
                            onOpen: { navigationPath.append(DraftFocus(draftID: draft.id)) },
                            onPickPath: { pickTarget = DraftPickTarget(id: draft.id) },
                            onPush: { push(draft) }
                        )
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if !draft.isSorting && !draft.isUnfiled {
                                Button {
                                    push(draft)
                                } label: {
                                    Label("Push", systemImage: "arrow.up.right")
                                }
                                .tint(.green)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                drafts.remove(draft.id)
                            } label: {
                                Label("Discard", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Drafts")
            .navigationDestination(for: DraftFocus.self) { focus in
                PhoneDraftDetailView(
                    focus: focus,
                    store: store,
                    listeningIndicator: AnyView(listeningIndicator),
                    onOpen: { navigationPath.append($0) },
                    onPickPath: { pickTarget = DraftPickTarget(id: focus.draftID) },
                    onPush: { draft in push(draft) }
                )
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    listeningIndicator
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if readyDrafts.count > 1 {
                        Button("Push All") { pushAll() }
                    }
                    Button {
                        isSettingsPresented = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Drafts settings")
                }
            }
        }
        .safeAreaInset(edge: .bottom) { typingBar }
        .onChange(of: drafts.drafts) { _, _ in
            // An open draft was pushed or discarded: drop it from the stack.
            if let index = navigationPath.firstIndex(where: { drafts.bullets(at: $0) == nil }) {
                navigationPath.removeSubrange(index...)
            }
        }
        .sheet(item: $pickTarget) { target in
            PhoneDraftPathPicker(headers: DraftHeaderIndex.headers(in: store.items)) { choice in
                apply(choice, to: target.id)
                pickTarget = nil
            }
        }
        .sheet(isPresented: $isSettingsPresented, onDismiss: {
            hasAPIKey = OpenAISettings.hasAPIKey
            updateListening()
        }) {
            PhoneDraftsSettingsView()
        }
        .onAppear {
            listener.onUtterance = { url in transcribe(url) }
            updateListening()
        }
        .onChange(of: isActive) { _, _ in updateListening() }
        .onChange(of: scenePhase) { _, _ in updateListening() }
        .onChange(of: isMuted) { _, _ in updateListening() }
        .onReceive(NotificationCenter.default.publisher(for: .openAIKeyChanged)) { _ in
            hasAPIKey = OpenAISettings.hasAPIKey
            updateListening()
        }
    }

    /// Listens while this tab is showing, the app is in front, a key is set and the
    /// user hasn't paused it.
    private func updateListening() {
        if isActive && scenePhase == .active && hasAPIKey && !isMuted {
            Task { await listener.start() }
        } else {
            listener.stop(flush: scenePhase == .active)
        }
    }

    // MARK: Parts

    @ViewBuilder
    private var listeningIndicator: some View {
        if hasAPIKey {
            Button {
                isMuted.toggle()
            } label: {
                HStack(spacing: 6) {
                    if listener.isListening {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                            .scaleEffect(listener.isHearingSpeech ? 1 + CGFloat(listener.level) * 0.6 : 1)
                            .animation(.easeOut(duration: 0.1), value: listener.level)
                        Text(listener.isHearingSpeech ? "Hearing you…" : "Listening")
                    } else {
                        Image(systemName: "mic.slash")
                        Text(isMuted ? "Paused" : "Off")
                    }
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            }
            .accessibilityLabel(isMuted ? "Resume listening" : "Pause listening")
        }
    }

    @ViewBuilder
    private var notices: some View {
        if !hasAPIKey {
            notice(systemImage: "key", color: .orange) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Add an OpenAI API key to dictate drafts.")
                    Button("Add Key") { isSettingsPresented = true }
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        if case .failed(let message) = listener.state {
            notice(systemImage: "mic.slash", color: .red) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                    if message == DraftListenerError.microphoneDenied.errorDescription,
                       let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") { UIApplication.shared.open(url) }
                            .font(.footnote.weight(.semibold))
                    }
                }
            }
        }
        if let errorMessage {
            notice(systemImage: "exclamationmark.triangle", color: .red, onDismiss: { self.errorMessage = nil }) {
                Text(errorMessage)
            }
        } else if let lastPushed {
            notice(systemImage: "checkmark.circle", color: .green, onDismiss: { self.lastPushed = nil }) {
                HStack {
                    Text("Pushed “\(lastPushed.title)”")
                    if let id = lastPushed.id {
                        Spacer()
                        Button("Show") { onOpenItem(id) }
                            .font(.footnote.weight(.semibold))
                    }
                }
            }
        }
    }

    private func notice<Content: View>(
        systemImage: String,
        color: Color,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.footnote)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(white: 0.10)))
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private var typingBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField(
                navigationPath.isEmpty
                    ? (hasAPIKey ? "Speak, or type a draft…" : "Type a draft…")
                    : (hasAPIKey ? "Speak, or type a bullet…" : "Type a bullet…"),
                text: $typedDraft,
                axis: .vertical
            )
                .lineLimit(1...5)
                .focused($isTypingFocused)
                .submitLabel(.send)
                .onSubmit(submitTyped)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Capsule().fill(Color(white: 0.12)))
            if !typedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: submitTyped) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                }
                .accessibilityLabel("Add draft")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    // MARK: Actions

    private func submitTyped() {
        let text = typedDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedDraft = ""
        errorMessage = nil
        if let focus = navigationPath.last {
            drafts.addBullet(text, at: focus)
            return
        }
        let headers = DraftHeaderIndex.headers(in: store.items)
        Task { await drafts.submit(text, headers: headers, currentID: nil) }
    }

    private func transcribe(_ url: URL) {
        let headers = DraftHeaderIndex.headers(in: store.items)
        // Speech goes where you are: into the open draft as a bullet, or a new draft.
        let target = navigationPath.last
        Task {
            let message: String?
            if let target, drafts.bullets(at: target) != nil {
                message = await drafts.transcribeIntoBullet(url, at: target, headers: headers)
            } else {
                message = await drafts.transcribeAndSubmit(url, headers: headers, currentID: nil)
            }
            if let message { errorMessage = message }
        }
    }

    private func push(_ draft: NoteDraft) {
        guard let pushed = drafts.push(draft, using: store.pushDraft) else { return }
        lastPushed = (pushed.title, pushed.landedIn)
        errorMessage = nil
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func pushAll() {
        var count = 0
        var last: (title: String, id: UUID?)?
        for draft in readyDrafts {
            if let pushed = drafts.push(draft, using: store.pushDraft) {
                count += 1
                last = (pushed.title, pushed.landedIn)
            }
        }
        if count == 1 { lastPushed = last } else if count > 1 { lastPushed = ("\(count) drafts", nil) }
    }

    private func apply(_ choice: PhoneDraftPathChoice, to id: UUID) {
        drafts.update(id) { value in
            switch choice {
            case .header(let headerID):
                value.headerID = headerID
                value.newHeader = nil
                value.text = DraftHeaderIndex.strippingPlace(from: value.text, path: store.titlePath(to: headerID))
            case .topLevel:
                value.headerID = nil
                value.newHeader = nil
            case .newHeader(let title):
                value.headerID = nil
                value.newHeader = title
            }
            value.isUnfiled = false
            value.notice = nil
        }
    }
}

// MARK: - Row

private struct PhoneDraftRow: View {
    let draft: NoteDraft
    @ObservedObject var store: OutlineStore
    let onOpen: () -> Void
    let onPickPath: () -> Void
    let onPush: () -> Void

    @ObservedObject private var drafts = DraftStore.shared

    private var text: Binding<String> {
        Binding(
            get: { drafts.draft(draft.id)?.text ?? draft.text },
            set: { value in drafts.update(draft.id) { $0.text = value } }
        )
    }

    private var pathText: String {
        guard let headerID = draft.headerID else { return "Top level" }
        let path = store.titlePath(to: headerID)
        return path.isEmpty ? "Missing note" : path.joined(separator: " › ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                if draft.isSorting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(draft.text == DraftStore.transcribingText ? "Transcribing…" : draft.text)
                            .foregroundStyle(.secondary)
                    }
                    if draft.text != DraftStore.transcribingText {
                        Text("Finding where it goes…")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    TextField("Empty draft", text: text, axis: .vertical)
                        .font(.body)
                        .lineLimit(1...10)
                    Button(action: onPickPath) {
                        HStack(spacing: 4) {
                            Image(systemName: draft.isUnfiled ? "questionmark.folder" : "arrow.turn.down.right")
                            if draft.isUnfiled {
                                Text("Choose where this goes")
                            } else {
                                Text(pathText)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                if let newHeader = draft.newHeader {
                                    Text("› + \(newHeader)")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    if let notice = draft.notice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button(action: onOpen) {
                        HStack(spacing: 4) {
                            Image(systemName: "list.bullet.indent")
                            Text(draft.bulletCount == 0
                                 ? "Add bullets"
                                 : draft.bulletCount == 1 ? "1 bullet" : "\(draft.bulletCount) bullets")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !draft.isSorting {
                Button(action: onPush) {
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 26))
                        .foregroundStyle(draft.isUnfiled ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(draft.isUnfiled)
                .accessibilityLabel("Push draft")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(white: 0.10)))
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

// MARK: - Open draft

/// A draft (or a bullet inside it) opened like a note: its title, where the draft goes,
/// and the bullets under it. Speech and typing add bullets here.
private struct PhoneDraftDetailView: View {
    let focus: DraftFocus
    @ObservedObject var store: OutlineStore
    let listeningIndicator: AnyView
    let onOpen: (DraftFocus) -> Void
    let onPickPath: () -> Void
    let onPush: (NoteDraft) -> Void

    @ObservedObject private var drafts = DraftStore.shared

    private var draft: NoteDraft? { drafts.draft(focus.draftID) }
    private var bullets: [DraftBullet] { drafts.bullets(at: focus) ?? [] }

    var body: some View {
        List {
            TextField("Untitled", text: Binding(
                get: { drafts.titles(for: focus).last ?? "" },
                set: { drafts.setTitle($0, at: focus) }
            ), axis: .vertical)
            .font(.title2.weight(.semibold))
            .lineLimit(1...4)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            if focus.bulletPath.isEmpty, let draft {
                Button(action: onPickPath) {
                    HStack(spacing: 4) {
                        Image(systemName: draft.isUnfiled ? "questionmark.folder" : "arrow.turn.down.right")
                        Text(draft.isUnfiled ? "Choose where this goes" : pathText(draft))
                            .lineLimit(1)
                            .truncationMode(.head)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            if bullets.isEmpty {
                Text("Keep talking. Each pause adds a bullet here. Tap a bullet's arrow to go deeper.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }

            ForEach(bullets) { bullet in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if bullet.isTranscribing {
                        ProgressView()
                        Text("Transcribing…")
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "circle.fill")
                            .font(.system(size: 6))
                            .foregroundStyle(.secondary)
                        TextField("Empty bullet", text: Binding(
                            get: { bullet.text },
                            set: { drafts.setBulletText(bullet.id, at: focus, to: $0) }
                        ), axis: .vertical)
                        .lineLimit(1...10)
                        Button {
                            onOpen(focus.opening(bullet.id))
                        } label: {
                            HStack(spacing: 3) {
                                if bullet.descendantCount > 0 {
                                    Text("\(bullet.descendantCount)")
                                        .font(.caption)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.leading, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open bullet")
                    }
                }
                .padding(.vertical, 4)
                .listRowBackground(Color.clear)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        drafts.removeBullet(bullet.id, at: focus)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(focus.bulletPath.isEmpty ? "Draft" : "Bullet")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                listeningIndicator
            }
            if let draft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Push") { onPush(draft) }
                        .disabled(draft.isUnfiled || draft.isSorting)
                }
            }
        }
    }

    private func pathText(_ draft: NoteDraft) -> String {
        var parts: [String]
        if let headerID = draft.headerID {
            let path = store.titlePath(to: headerID)
            parts = path.isEmpty ? ["Missing note"] : path
        } else {
            parts = ["Top level"]
        }
        if let newHeader = draft.newHeader { parts.append("+ \(newHeader)") }
        return parts.joined(separator: " › ")
    }
}

// MARK: - Path picker

enum PhoneDraftPathChoice {
    case header(UUID)
    case topLevel
    case newHeader(String)
}

private struct PhoneDraftPathPicker: View {
    let headers: [DraftHeader]
    let onChoose: (PhoneDraftPathChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    private var results: [DraftHeader] {
        trimmedQuery.isEmpty ? headers : DraftHeaderIndex.rank(trimmedQuery, in: headers, limit: 40).map(\.header)
    }

    var body: some View {
        NavigationStack {
            List {
                if trimmedQuery.isEmpty {
                    Button {
                        onChoose(.topLevel)
                    } label: {
                        Label("Top level", systemImage: "house")
                    }
                }
                ForEach(results) { header in
                    Button {
                        onChoose(.header(header.id))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(header.title)
                                .foregroundStyle(.primary)
                            if header.path.count > 1 {
                                Text(header.path.dropLast().joined(separator: " › "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }
                    }
                }
                if !trimmedQuery.isEmpty {
                    Button {
                        onChoose(.newHeader(trimmedQuery))
                    } label: {
                        Label("New top-level note “\(trimmedQuery)”", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("Where does it go?")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search, e.g. “acme todo”")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Settings

private struct PhoneDraftsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var keyInput = ""
    @State private var hasSavedKey = OpenAIKeychain.read() != nil
    @State private var keyStatus: String?
    @State private var keyStatusIsError = false
    @State private var isChecking = false
    @AppStorage(OpenAISettings.transcriptionModelKey) private var transcriptionModel = ""
    @AppStorage(OpenAISettings.routingModelKey) private var routingModel = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if hasSavedKey {
                        LabeledContent("API key", value: "Saved in Keychain")
                        Button("Check Key") { check() }
                            .disabled(isChecking)
                        Button("Remove Key", role: .destructive) { removeKey() }
                    } else {
                        SecureField("sk-…", text: $keyInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit(saveKey)
                        Button("Save Key", action: saveKey)
                            .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isChecking)
                    }
                    if isChecking {
                        HStack {
                            ProgressView()
                            Text("Checking key…").foregroundStyle(.secondary)
                        }
                    } else if let keyStatus {
                        Text(keyStatus)
                            .foregroundStyle(keyStatusIsError ? .red : .secondary)
                    }
                } header: {
                    Text("OpenAI")
                } footer: {
                    Text("Drafts sends your recording to OpenAI to transcribe it, and the draft text plus your note titles to pick where it goes. The key is stored in this device's Keychain.")
                }

                Section {
                    TextField(OpenAISettings.defaultTranscriptionModel, text: $transcriptionModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField(OpenAISettings.defaultRoutingModel, text: $routingModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Models")
                } footer: {
                    Text("Transcription, then sorting. Leave empty for the defaults.")
                }
            }
            .navigationTitle("Drafts Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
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
