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

// MARK: - Utterance capture

/// Listens to the microphone and cuts speech into utterances at pauses (simple voice
/// activity detection on the input level). Runs on the audio thread, so it is
/// deliberately not main-actor isolated.
nonisolated final class UtteranceCapture: @unchecked Sendable {
    static let sampleRate: Double = 16_000

    /// Silence that ends an utterance.
    var endOfUtteranceSilence: Double = 1.4
    /// Shorter bursts (a cough, a click) are dropped.
    var minimumSpeech: Double = 0.35
    /// Long monologues are cut here so each request stays small.
    var maximumUtterance: Double = 90
    /// Audio kept from just before speech starts, so the first word isn't clipped.
    var preRoll: Double = 0.35

    private let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: UtteranceCapture.sampleRate,
        channels: 1,
        interleaved: false
    )!
    private var converter: AVAudioConverter?
    private var isRunning = false

    private let onLevel: @Sendable (Float, Bool) -> Void
    private let onUtterance: @Sendable ([Float]) -> Void

    private var noiseFloor: Float = -60
    private var preRollSamples: [Float] = []
    private var utterance: [Float] = []
    private var isInUtterance = false
    private var voicedSeconds = 0.0
    private var silentSeconds = 0.0

    /// - Parameters:
    ///   - onLevel: input level 0…1 and whether speech is being heard.
    ///   - onUtterance: 16 kHz mono samples of one finished utterance.
    init(
        onLevel: @escaping @Sendable (Float, Bool) -> Void,
        onUtterance: @escaping @Sendable ([Float]) -> Void
    ) {
        self.onLevel = onLevel
        self.onUtterance = onUtterance
    }

    func start() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceInstructionError.noMicrophone
        }
        converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        guard converter != nil else { throw VoiceInstructionError.noAudioFormat }

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    /// Stops listening. An utterance in progress is delivered when `flush` is true.
    func stop(flush: Bool) {
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        if flush, isInUtterance { finishUtterance() }
        reset()
    }

    private func reset() {
        utterance = []
        preRollSamples = []
        isInUtterance = false
        voicedSeconds = 0
        silentSeconds = 0
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var delivered = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if delivered {
                inputStatus.pointee = .noDataNow
                return nil
            }
            delivered = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let channel = output.floatChannelData?[0] else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        handle(samples)
    }

    private func handle(_ samples: [Float]) {
        let duration = Double(samples.count) / Self.sampleRate
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(max(samples.count, 1))).squareRoot()
        let decibels = 20 * log10(max(rms, 0.000_01))
        let threshold = max(noiseFloor + 12, -48)
        let isLoud = decibels > threshold

        if !isInUtterance {
            // Follow the room's background level while nobody is talking.
            noiseFloor += 0.05 * (decibels - noiseFloor)
            noiseFloor = min(max(noiseFloor, -75), -35)
        }

        onLevel(min(max((decibels + 55) / 50, 0), 1), isInUtterance || isLoud)

        if isInUtterance {
            utterance.append(contentsOf: samples)
            if isLoud {
                voicedSeconds += duration
                silentSeconds = 0
            } else {
                silentSeconds += duration
            }
            let length = Double(utterance.count) / Self.sampleRate
            if silentSeconds >= endOfUtteranceSilence || length >= maximumUtterance {
                finishUtterance()
            }
        } else if isLoud {
            isInUtterance = true
            utterance = preRollSamples + samples
            preRollSamples = []
            voicedSeconds = duration
            silentSeconds = 0
        } else {
            preRollSamples.append(contentsOf: samples)
            let keep = Int(preRoll * Self.sampleRate)
            if preRollSamples.count > keep {
                preRollSamples.removeFirst(preRollSamples.count - keep)
            }
        }
    }

    private func finishUtterance() {
        let samples = utterance
        let voiced = voicedSeconds
        let silence = silentSeconds
        utterance = []
        isInUtterance = false
        voicedSeconds = 0
        silentSeconds = 0
        guard voiced >= minimumSpeech else { return }
        // Keep a little of the trailing silence; drop the rest.
        let trailing = Int(max(0, silence - 0.3) * Self.sampleRate)
        onUtterance(trailing > 0 && trailing < samples.count ? Array(samples.dropLast(trailing)) : samples)
    }

    /// 16-bit PCM WAV for the transcription upload.
    static func wavData(from samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1)) // PCM
        append(UInt16(1)) // mono
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * 2)
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(byteCount)
        data.reserveCapacity(data.count + samples.count * 2)
        for sample in samples {
            append(Int16(max(-1, min(1, sample)) * Float(Int16.max)))
        }
        return data
    }
}

// MARK: - Listener

/// Keeps the microphone open while the Drafts page is showing and hands over each
/// utterance as a WAV file.
@MainActor
final class DraftListener: ObservableObject {
    enum State: Equatable {
        case off
        case listening
        case failed(String)
    }

    @Published private(set) var state: State = .off
    @Published private(set) var level: Float = 0
    @Published private(set) var isHearingSpeech = false

    private var capture: UtteranceCapture?
    var onUtterance: ((URL) -> Void)?

    var isListening: Bool { state == .listening }

    private var isStarting = false
    /// Set by `stop` while starting, so a start that finishes later doesn't turn the
    /// microphone back on.
    private var stopRequested = false

    /// Lets audio-thread callbacks reach the listener without capturing it strongly.
    private struct WeakReference: @unchecked Sendable {
        weak var listener: DraftListener?
    }

    func start() async {
        guard capture == nil, !isStarting else { return }
        isStarting = true
        stopRequested = false
        defer { isStarting = false }
        do {
            try await Self.ensureMicrophoneAccess()
            guard !stopRequested else { return }
            let reference = WeakReference(listener: self)
            let capture = UtteranceCapture(
                onLevel: { level, hearing in
                    Task { @MainActor in
                        guard let listener = reference.listener, listener.capture != nil else { return }
                        listener.level = level
                        if listener.isHearingSpeech != hearing { listener.isHearingSpeech = hearing }
                    }
                },
                onUtterance: { samples in
                    let data = UtteranceCapture.wavData(from: samples)
                    Task { @MainActor in
                        let url = FileManager.default.temporaryDirectory
                            .appendingPathComponent("subnote-draft-\(UUID().uuidString).wav")
                        guard (try? data.write(to: url)) != nil else { return }
                        reference.listener?.onUtterance?(url)
                    }
                }
            )
            try capture.start()
            self.capture = capture
            state = .listening
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Stops listening. What was being said is still delivered when `flush` is true.
    func stop(flush: Bool = true) {
        if isStarting { stopRequested = true }
        capture?.stop(flush: flush)
        capture = nil
        level = 0
        isHearingSpeech = false
        if case .failed = state { return }
        state = .off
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
    @FocusState private var isTypingFocused: Bool

    var body: some View {
        let headers = DraftHeaderIndex.headers(in: store.items)
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    title
                    notices
                    ForEach(drafts.drafts) { draft in
                        DraftRow(
                            draft: draft,
                            store: store,
                            headers: headers,
                            onPush: { push(draft) },
                            onDelete: { drafts.remove(draft.id) }
                        )
                    }
                    typingRow(headers: headers)
                    if drafts.drafts.isEmpty {
                        emptyHint
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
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
        .onExitCommand(perform: onClose)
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
            Button(action: onClose) {
                Image(systemName: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .help("Back to notes (Esc)")

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Drafts")

            Spacer()

            if drafts.drafts.filter({ !$0.isSorting && !$0.isUnfiled }).count > 1 {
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
                if VoiceInstructionError.microphoneDenied.errorDescription == message {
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

    /// The last row: type a draft like a new note.
    private func typingRow(headers: [DraftHeader]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .frame(width: 34, height: 34)
            TextField(
                hasAPIKey ? "Speak, or type a draft…" : "Type a draft, e.g. “website todo: fix the footer”",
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
        let currentID = currentItemID
        Task { await drafts.submit(text, headers: headers, currentID: currentID) }
    }

    private func transcribe(_ url: URL) {
        let headers = DraftHeaderIndex.headers(in: store.items)
        let placeholderID = drafts.addPlaceholder(DraftStore.transcribingText)
        let currentID = currentItemID
        // Header titles help the transcriber spell names the way the outline does.
        let vocabulary = Array(Set(headers.map(\.title))).sorted().prefix(80).joined(separator: ", ")
        Task {
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                let text = try await OpenAIClient.transcribe(
                    fileURL: url,
                    prompt: vocabulary.isEmpty ? nil : "Quick notes filed under headers such as: \(vocabulary)."
                )
                guard !text.isEmpty else {
                    drafts.remove(placeholderID)
                    return
                }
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

// MARK: - Row

/// One draft, drawn like an outline row: a bullet, the editable text, and below it where
/// it will go. Push and discard appear on hover.
private struct DraftRow: View {
    let draft: NoteDraft
    @ObservedObject var store: OutlineStore
    let headers: [DraftHeader]
    let onPush: () -> Void
    let onDelete: () -> Void

    @ObservedObject private var drafts = DraftStore.shared
    @State private var isPickingPath = false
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
                } else {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 34, height: 34)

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
                    pathButton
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

    private var pathSegments: [String] {
        guard let headerID = draft.headerID else { return ["Top level"] }
        let path = store.path(for: headerID)
        return path.isEmpty ? ["Missing note"] : path
    }

    private var pathButton: some View {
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
