//
//  DraftsPage.swift
//  SoSimple
//
//  The Drafts page: capture first, file later. It opens from the left sidebar and looks
//  like a normal note. While it's open the microphone is always listening: every time
//  you pause, what you said is transcribed by OpenAI, a fast model picks the header it
//  belongs under, and it appears here as a draft. Check the text and the path, change
//  either, then push it into the outline; pushed drafts disappear.
//

import AVFoundation
import AppKit
import Combine
import SwiftUI

// MARK: - Sidebar entry

/// "Drafts" at the top of the left sidebar.
struct DraftsSidebarRow: View {
    let isOpen: Bool
    let onOpen: () -> Void
    @ObservedObject private var drafts = DraftStore.shared
    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: isOpen ? "waveform" : "tray.and.arrow.down")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isOpen ? Color.red : Color.secondary)
                    .symbolEffect(.variableColor.iterative, isActive: isOpen)
                    .frame(width: 16)
                Text("Drafts")
                    .font(.system(size: 13, weight: isOpen ? .semibold : .regular))
                Spacer(minLength: 4)
                if !drafts.drafts.isEmpty {
                    Text("\(drafts.drafts.count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(isOpen ? 0.10 : (isHovering ? 0.06 : 0)))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(isOpen ? "Drafts is open and listening (⇧⌘D)" : "Speak notes now, file them later (⇧⌘D)")
    }
}

// MARK: - Page

struct DraftsPage: View {
    @ObservedObject var store: OutlineStore
    /// The note open in the editor; only used to break ties between same-named headers.
    let currentItemID: UUID?
    let onOpenItem: (UUID) -> Void
    let onClose: () -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @StateObject private var listener = DraftListener()
    /// The user turned the microphone off on this page.
    @State private var isMuted = false
    @State private var hasAPIKey = OpenAISettings.hasAPIKey
    @State private var typedDraft = ""
    @State private var errorMessage: String?
    @State private var lastPushed: (title: String, id: UUID?)?
    /// The draft (or bullet inside it) that is open. While one is open, speech and typing
    /// add bullets to it instead of new drafts.
    @State private var focus: DraftFocus?
    @FocusState private var isTypingFocused: Bool

    var body: some View {
        let headers = DraftHeaderIndex.headers(in: store.items)
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let focus, drafts.bullets(at: focus) != nil {
                        focusedContent(focus, headers: headers)
                    } else {
                        title
                        notices
                        ForEach(drafts.drafts) { draft in
                            DraftRow(
                                draft: draft,
                                store: store,
                                headers: headers,
                                onOpen: { open(DraftFocus(draftID: draft.id)) },
                                onPush: { push(draft) },
                                onDelete: { drafts.remove(draft.id) }
                            )
                        }
                        typingRow(headers: headers)
                        if drafts.drafts.isEmpty {
                            emptyHint
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onChange(of: drafts.drafts) { _, _ in
            // The open draft was pushed or discarded: go back to the list.
            if let focus, drafts.bullets(at: focus) == nil { self.focus = nil }
        }
        .surfaceBackground(.editor)
        .onAppear {
            listener.onUtterance = { url in transcribe(url) }
            updateListening()
        }
        .onDisappear { listener.stop(flush: true) }
        .onChange(of: isMuted) { _, _ in updateListening() }
        .onReceive(NotificationCenter.default.publisher(for: .openAIKeyChanged)) { _ in
            hasAPIKey = OpenAISettings.hasAPIKey
            updateListening()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            hasAPIKey = OpenAISettings.hasAPIKey
            updateListening()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            // The microphone only stays on while Subnote is in front.
            listener.stop(flush: true)
        }
        .onExitCommand(perform: goBack)
    }

    private func open(_ newFocus: DraftFocus) {
        focus = newFocus
        typedDraft = ""
        isTypingFocused = true
    }

    /// Up one level: bullet → its parent → the draft → the drafts list → notes.
    private func goBack() {
        if let focus {
            self.focus = focus.parent
        } else {
            onClose()
        }
    }

    /// Listens whenever the page is showing, Subnote is in front, a key is set and the
    /// user hasn't muted it.
    private func updateListening() {
        if hasAPIKey && !isMuted && NSApp.isActive {
            Task { await listener.start() }
        } else {
            listener.stop(flush: true)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: goBack) {
                Image(systemName: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .help(focus == nil ? "Back to notes (Esc)" : "Back (Esc)")

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("Drafts") { focus = nil }
                .buttonStyle(.plain)
                .disabled(focus == nil)

            if let focus {
                let titles = drafts.titles(for: focus)
                ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button {
                        self.focus = DraftFocus(draftID: focus.draftID, bulletPath: Array(focus.bulletPath.prefix(index)))
                    } label: {
                        Text(title.isEmpty ? "Untitled" : title)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 180, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(index == titles.count - 1)
                }
            }

            Spacer()

            if let focus, let draft = drafts.draft(focus.draftID) {
                Button("Push") { push(draft) }
                    .buttonStyle(.borderless)
                    .disabled(draft.isUnfiled || draft.isSorting)
                    .help(draft.isUnfiled ? "Pick where this goes first" : "Push this draft and its bullets into the outline")
            } else if drafts.drafts.filter({ !$0.isSorting && !$0.isUnfiled }).count > 1 {
                Button("Push All") { pushAll() }
                    .buttonStyle(.borderless)
                    .help("Push every draft that has a place")
            }
            listeningIndicator
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private var listeningIndicator: some View {
        if hasAPIKey {
            Button {
                isMuted.toggle()
            } label: {
                HStack(spacing: 5) {
                    if listener.isListening {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 7, height: 7)
                            .scaleEffect(listener.isHearingSpeech ? 1 + CGFloat(listener.level) * 0.6 : 1)
                            .animation(.easeOut(duration: 0.1), value: listener.level)
                        Text(listener.isHearingSpeech ? "Hearing you…" : "Listening")
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "mic.slash")
                            .foregroundStyle(.secondary)
                        Text(isMuted ? "Paused" : "Not listening")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(isMuted ? "Resume listening" : "Pause listening")
        }
    }

    // MARK: Body parts

    private var title: some View {
        Text("Drafts")
            .font(.system(size: 18, weight: .semibold))
            .frame(height: 34, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
    }

    @ViewBuilder
    private var notices: some View {
        if !hasAPIKey {
            notice(systemImage: "key", color: .orange) {
                Text("Add an OpenAI API key to dictate drafts. Typed drafts still work.")
                SettingsLink { Text("Add Key…") }
                    .controlSize(.small)
            }
        }
        if case .failed(let message) = listener.state {
            notice(systemImage: "mic.slash", color: .red) {
                Text(message)
                if DraftListenerError.microphoneDenied.errorDescription == message {
                    Button("Open Microphone Settings…") { VoiceInstructionError.openMicrophoneSettings() }
                        .controlSize(.small)
                }
            }
        }
        if let errorMessage {
            notice(systemImage: "exclamationmark.triangle", color: .red, onDismiss: { self.errorMessage = nil }) {
                Text(errorMessage)
            }
        } else if let lastPushed {
            notice(systemImage: "checkmark.circle", color: .secondary, onDismiss: { self.lastPushed = nil }) {
                Text("Pushed “\(lastPushed.title)”")
                if let id = lastPushed.id {
                    Button("Show") { onOpenItem(id) }
                        .controlSize(.small)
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
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            HStack(spacing: 8) { content() }
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
    }

    /// An open draft or bullet: its title like a zoomed-in note, then its bullets.
    @ViewBuilder
    private func focusedContent(_ focus: DraftFocus, headers: [DraftHeader]) -> some View {
        TextField("Untitled", text: Binding(
            get: { drafts.titles(for: focus).last ?? "" },
            set: { drafts.setTitle($0, at: focus) }
        ), axis: .vertical)
        .textFieldStyle(.plain)
        .font(.system(size: 18, weight: .semibold))
        .lineLimit(1...4)
        .padding(.horizontal, 8)
        .padding(.top, 6)
        if focus.bulletPath.isEmpty, let draft = drafts.draft(focus.draftID) {
            DraftPathButton(draft: draft, store: store, headers: headers)
                .padding(.horizontal, 8)
                .padding(.top, 4)
        }
        Spacer().frame(height: 12)
        notices
        ForEach(drafts.bullets(at: focus) ?? []) { bullet in
            DraftBulletRow(
                bullet: bullet,
                focus: focus,
                onOpen: { open(focus.opening(bullet.id)) }
            )
        }
        typingRow(headers: headers)
        if (drafts.bullets(at: focus) ?? []).isEmpty {
            Text("Keep talking. Each pause adds a bullet here. Click a bullet's dot to go deeper.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.leading, 42)
                .padding(.top, 8)
        }
    }

    /// The last row: type a draft (or, inside a draft, a bullet) like a new note.
    private func typingRow(headers: [DraftHeader]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(width: 34, height: 34)
            TextField(
                focus != nil
                    ? (hasAPIKey ? "Speak, or type a bullet…" : "Type a bullet…")
                    : (hasAPIKey ? "Speak, or type a draft…" : "Type a draft, e.g. “website todo: fix the footer”"),
                text: $typedDraft,
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 16))
            .lineLimit(1...6)
            .focused($isTypingFocused)
            .padding(.vertical, 7)
            .onSubmit { submitTyped(headers: headers) }
        }
    }

    private var emptyHint: some View {
        Text("Just talk. Each time you pause, what you said becomes a draft and is sorted under the right note: “Acme website todo, fix the footer” or “app idea, offline mode”. Check it, then push it into place.")
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 42)
            .padding(.trailing, 8)
            .padding(.top, 8)
    }

    // MARK: Actions

    private func submitTyped(headers: [DraftHeader]) {
        let text = typedDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        typedDraft = ""
        errorMessage = nil
        isTypingFocused = true
        if let focus {
            drafts.addBullet(text, at: focus)
            return
        }
        let currentID = currentItemID
        Task { await drafts.submit(text, headers: headers, currentID: currentID) }
    }

    private func transcribe(_ url: URL) {
        let headers = DraftHeaderIndex.headers(in: store.items)
        // Speech goes where you are: into the open draft as a bullet, or a new draft.
        let target = focus
        let currentID = currentItemID
        Task {
            let message: String?
            if let target, drafts.bullets(at: target) != nil {
                message = await drafts.transcribeIntoBullet(url, at: target, headers: headers)
            } else {
                message = await drafts.transcribeAndSubmit(url, headers: headers, currentID: currentID)
            }
            if let message { errorMessage = message }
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

    /// Pushes one draft (with its bullets) and removes it. Returns what to show, or nil
    /// when it couldn't be pushed.
    private func pushToOutline(_ draft: NoteDraft) -> (title: String, id: UUID?)? {
        guard let pushed = drafts.push(draft, using: store.pushDraft) else { return nil }
        store.flashHighlight([pushed.noteID])
        return (pushed.title, pushed.landedIn)
    }
}

// MARK: - Row

/// One draft, drawn like an outline row: a bullet, the editable text, and below it where
/// it will go. Push and discard appear on hover.
private struct DraftRow: View {
    let draft: NoteDraft
    @ObservedObject var store: OutlineStore
    let headers: [DraftHeader]
    let onOpen: () -> Void
    let onPush: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @State private var isHovering = false

    private var text: Binding<String> {
        Binding(
            get: { drafts.draft(draft.id)?.text ?? draft.text },
            set: { value in drafts.update(draft.id) { $0.text = value } }
        )
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Group {
                if draft.isSorting {
                    ProgressView().controlSize(.mini)
                        .frame(width: 34, height: 34)
                } else {
                    DraftBulletDot(hasChildren: !draft.bullets.isEmpty, action: onOpen)
                        .help("Open to brainstorm bullets under this draft")
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                if draft.isSorting {
                    Text(draft.text == DraftStore.transcribingText ? "Transcribing…" : draft.text)
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 7)
                    Text(draft.text == DraftStore.transcribingText ? " " : "Finding where it goes…")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                } else {
                    TextField("Empty draft", text: text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16))
                        .lineLimit(1...10)
                        .padding(.top, 7)
                    HStack(spacing: 6) {
                        DraftPathButton(draft: draft, store: store, headers: headers)
                        if draft.bulletCount > 0 {
                            Button(action: onOpen) {
                                Text(draft.bulletCount == 1 ? "1 bullet" : "\(draft.bulletCount) bullets")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Open")
                        }
                    }
                    if let notice = draft.notice {
                        Text(notice)
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !draft.isSorting {
                HStack(spacing: 4) {
                    Button(action: onDelete) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Discard draft")
                    Button(action: onPush) {
                        Image(systemName: "arrow.up.right.circle.fill")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(.borderless)
                    .disabled(draft.isUnfiled || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help(draft.isUnfiled ? "Pick where this goes first" : "Push into the outline")
                }
                .frame(height: 34)
                .opacity(isHovering || draft.isUnfiled ? 1 : 0.35)
            }
        }
        .padding(.bottom, 8)
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

}

/// Where a draft will go, as a breadcrumb. Click to pick another place.
struct DraftPathButton: View {
    let draft: NoteDraft
    @ObservedObject var store: OutlineStore
    let headers: [DraftHeader]

    @ObservedObject private var drafts = DraftStore.shared
    @State private var isPickingPath = false

    private var pathSegments: [String] {
        guard let headerID = draft.headerID else { return ["Top level"] }
        let path = store.path(for: headerID)
        return path.isEmpty ? ["Missing note"] : path
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                isPickingPath = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: draft.isUnfiled ? "questionmark.folder" : "arrow.turn.down.right")
                    if draft.isUnfiled {
                        Text("Choose where this goes…")
                    } else {
                        Text(pathSegments.joined(separator: " › "))
                            .lineLimit(1)
                            .truncationMode(.head)
                        if let newHeader = draft.newHeader {
                            Text("› + \(newHeader)")
                                .foregroundStyle(Color.accentColor)
                                .help("A new note that will be created when you push")
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(draft.isUnfiled ? Color.orange : Color.secondary)
                .contentShape(Rectangle())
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
                            value.text = DraftHeaderIndex.strippingPlace(from: value.text, path: store.path(for: id))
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
                .help("Don't create a new note; file it directly in \(pathSegments.last ?? "this note")")
            }
        }
    }
}

/// One bullet inside an open draft: a dot (click to open it), editable text, and
/// discard on hover.
private struct DraftBulletRow: View {
    let bullet: DraftBullet
    let focus: DraftFocus
    let onOpen: () -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if bullet.isTranscribing {
                ProgressView().controlSize(.mini)
                    .frame(width: 34, height: 34)
                Text("Transcribing…")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 7)
                Spacer()
            } else {
                DraftBulletDot(hasChildren: !bullet.children.isEmpty, action: onOpen)
                    .help("Open to add bullets under this one")
                TextField("Empty bullet", text: Binding(
                    get: { bullet.text },
                    set: { drafts.setBulletText(bullet.id, at: focus, to: $0) }
                ), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .lineLimit(1...10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                if bullet.descendantCount > 0 {
                    Text("\(bullet.descendantCount)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .frame(height: 34)
                        .padding(.trailing, 6)
                }
                Button {
                    drafts.removeBullet(bullet.id, at: focus)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .frame(height: 34)
                .opacity(isHovering ? 1 : 0)
                .help("Delete bullet")
            }
        }
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// The bullet in front of a draft or a draft bullet: a dot, or a chevron when it has
/// bullets under it. Clicking it opens it, like zooming into a note.
struct DraftBulletDot: View {
    let hasChildren: Bool
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if hasChildren {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                } else {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 22, height: 22)
            .background(Circle().fill(Color.primary.opacity(isHovering ? 0.1 : 0)))
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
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
