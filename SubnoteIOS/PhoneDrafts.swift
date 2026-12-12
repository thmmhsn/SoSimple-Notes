//
//  PhoneDrafts.swift
//  Subnote iOS
//
//  The Drafts tab: capture first, file later. While the tab is showing the microphone
//  is always listening; every pause turns what you said into a draft, transcribed by
//  OpenAI and sorted under the right note by a fast model. Open a draft and keep
//  talking to add bullets to it. Push it into the outline when it's ready.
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
    @State private var errorMessage: String?
    @State private var lastPushed: (title: String, id: UUID?)?
    @State private var pickTarget: DraftPickTarget?
    @State private var isSettingsPresented = false
    /// The open draft, if any. Speech goes into it as bullets.
    @State private var navigationPath: [DraftFocus] = []
    /// A draft just made with +: its title gets the cursor.
    @State private var newDraftID: UUID?

    private var readyDrafts: [NoteDraft] {
        drafts.drafts.filter { !$0.isSorting && !$0.isUnfiled }
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                List {
                    notices
                    Section {
                        if drafts.drafts.isEmpty {
                            ContentUnavailableView(
                                "No Drafts",
                                systemImage: "waveform",
                                description: Text(hasAPIKey
                                    ? "Just talk. Each pause becomes a draft, sorted under the right note."
                                    : "Tap + to add a draft. Add an OpenAI key in settings to dictate.")
                            )
                            .listRowBackground(Color.clear)
                        } else {
                            ForEach(drafts.drafts) { draft in
                                draftRow(draft)
                                    .id(draft.id)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Color.black)
                .floatingAddButton(accessibilityLabel: "Add Draft") {
                    let id = drafts.addDraft()
                    newDraftID = id
                    navigationPath = [DraftFocus(draftID: id)]
                }
            }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: DraftFocus.self) { focus in
                PhoneDraftDetailView(
                    draftID: focus.draftID,
                    store: store,
                    focusesTitle: newDraftID == focus.draftID,
                    onPickPath: { pickTarget = DraftPickTarget(id: focus.draftID) },
                    onPush: { draft in push(draft) }
                )
                .toolbar {
                    ToolbarItem(placement: .principal) { listeningIndicator }
                }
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
        .onChange(of: drafts.drafts) { _, _ in
            // The open draft was pushed or discarded: go back to the list.
            if let focus = navigationPath.first, drafts.draft(focus.draftID) == nil {
                navigationPath = []
            }
        }
        .onChange(of: navigationPath) { _, path in
            if path.isEmpty { newDraftID = nil }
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

    // MARK: Rows

    /// A draft looks like a pinned note: its text, and where it goes underneath. Tapping
    /// the row opens it.
    private func draftRow(_ draft: NoteDraft) -> some View {
        NavigationLink(value: DraftFocus(draftID: draft.id)) {
            VStack(alignment: .leading, spacing: 4) {
                if draft.isSorting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(draft.text == DraftStore.transcribingText ? "Transcribing…" : draft.text)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(draft.text.isEmpty ? "Untitled" : draft.text)
                        .foregroundStyle(draft.text.isEmpty ? .secondary : .primary)
                        .lineLimit(3)
                    Text(draft.isUnfiled ? "Choose where this goes" : placeText(for: draft))
                        .font(.caption)
                        .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(draft.isSorting)
        .containedListRow()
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
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                drafts.remove(draft.id)
            } label: {
                Label("Discard", systemImage: "trash")
            }
            if !draft.isSorting {
                Button {
                    pickTarget = DraftPickTarget(id: draft.id)
                } label: {
                    Label("Move", systemImage: "arrow.up.arrow.down")
                }
                .tint(.orange)
            }
        }
    }

    private func placeText(for draft: NoteDraft) -> String {
        PhoneDraftDetailView.placeText(for: draft, store: store)
    }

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
        .containedListRow()
    }

    // MARK: Actions

    private func transcribe(_ url: URL) {
        let headers = DraftHeaderIndex.headers(in: store.items)
        // Speech goes where you are: into the open draft as a bullet, or a new draft.
        let target = navigationPath.first
        Task {
            let message: String?
            if let target, drafts.draft(target.draftID) != nil {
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

// MARK: - Open draft

/// An open draft, laid out like an open note: the title, where it goes, and its bullets
/// as normal note rows. Bullets don't nest.
private struct PhoneDraftDetailView: View {
    let draftID: UUID
    @ObservedObject var store: OutlineStore
    let focusesTitle: Bool
    let onPickPath: () -> Void
    let onPush: (NoteDraft) -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @State private var editingBulletID: UUID?
    @FocusState private var isTitleFocused: Bool

    private var draft: NoteDraft? { drafts.draft(draftID) }
    private var focus: DraftFocus { DraftFocus(draftID: draftID) }

    static func placeText(for draft: NoteDraft, store: OutlineStore) -> String {
        var parts: [String]
        if let headerID = draft.headerID {
            let path = store.titlePath(to: headerID)
            parts = path.isEmpty ? ["Missing note"] : path
        } else {
            parts = ["Top level"]
        }
        if let newHeader = draft.newHeader { parts.append("+ \(newHeader)") }
        return parts.map(titleHidingSidebarMarkers).joined(separator: " / ")
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            List {
                if let draft {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Title", text: Binding(
                            get: { drafts.draft(draftID)?.text ?? "" },
                            set: { value in drafts.update(draftID) { $0.text = value } }
                        ), axis: .vertical)
                        .font(.title3.weight(.semibold))
                        .textFieldStyle(.plain)
                        .focused($isTitleFocused)
                        .submitLabel(.done)
                        .onSubmit(titleSubmitted)

                        Button(action: onPickPath) {
                            Text(draft.isSorting
                                 ? "Finding where it goes…"
                                 : draft.isUnfiled ? "Choose where this goes" : Self.placeText(for: draft, store: store))
                                .font(.caption)
                                .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        .buttonStyle(.plain)
                        .disabled(draft.isSorting)
                    }
                    .padding(.vertical, 4)
                    .containedListRow(showsBackground: false)

                    Section {
                        ForEach(draft.bullets) { bullet in
                            bulletRow(bullet)
                                .id(bullet.id)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .floatingAddButton(accessibilityLabel: "Add Bullet") {
                if let id = drafts.addBullet("", at: focus) {
                    editingBulletID = id
                    DispatchQueue.main.async {
                        withAnimation { scrollProxy.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
        }
        .navigationTitle(draft.map { $0.text.isEmpty ? "Draft" : $0.text } ?? "Draft")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let draft {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Push") { onPush(draft) }
                        .disabled(draft.isUnfiled || draft.isSorting)
                }
            }
        }
        .onAppear {
            if focusesTitle { isTitleFocused = true }
        }
        .onDisappear {
            // A draft made with + and left empty isn't kept.
            if let draft, draft.text.trimmingCharacters(in: .whitespaces).isEmpty, draft.bullets.isEmpty {
                drafts.remove(draftID)
            }
        }
    }

    private func bulletRow(_ bullet: DraftBullet) -> some View {
        HStack(alignment: .center, spacing: 8) {
            if bullet.isTranscribing {
                ProgressView()
                Text("Transcribing…")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            } else {
                ReturnSubmittingTextView(
                    text: Binding(
                        get: { bullet.text },
                        set: { drafts.setBulletText(bullet.id, at: focus, to: $0) }
                    ),
                    isFocused: editingBulletID == bullet.id,
                    isComplete: false,
                    onFocus: { editingBulletID = bullet.id },
                    onBlur: {
                        if editingBulletID == bullet.id { editingBulletID = nil }
                    },
                    onSubmit: { carriedText in
                        // Return closes the keyboard. The text view already cut what
                        // followed the cursor, so put it back.
                        let current = drafts.bullets(at: focus)?.first { $0.id == bullet.id }?.text ?? ""
                        let full = current + carriedText
                        if full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            drafts.removeBullet(bullet.id, at: focus)
                        } else if !carriedText.isEmpty {
                            drafts.setBulletText(bullet.id, at: focus, to: full)
                        }
                        editingBulletID = nil
                    },
                    returnKeyType: .done
                )
            }
        }
        .contentShape(Rectangle())
        .containedListRow()
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                drafts.removeBullet(bullet.id, at: focus)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// Return in the title closes the keyboard; a new draft gets sorted.
    private func titleSubmitted() {
        isTitleFocused = false
        guard let draft else { return }
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, draft.isUnfiled, draft.headerID == nil, draft.newHeader == nil, draft.notice == nil {
            let headers = DraftHeaderIndex.headers(in: store.items)
            Task { await drafts.submit(text, replacing: draftID, headers: headers, currentID: nil) }
        }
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
