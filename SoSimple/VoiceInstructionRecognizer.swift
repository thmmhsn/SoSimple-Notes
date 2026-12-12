//
//  VoiceInstructionRecognizer.swift
//  SoSimple
//
//  On-device speech-to-text for the voice note agent. Uses Apple's SpeechAnalyzer
//  (SpeechTranscriber, falling back to DictationTranscriber) so audio never leaves the
//  Mac. The spoken words are not inserted into notes: they become an instruction for
//  the local Ollama editor, which then proposes an edit.
//

import AppKit
import AVFoundation
import Combine
import CoreMedia
import Darwin
import Speech
import SwiftUI

enum VoiceInstructionError: LocalizedError {
    case microphoneDenied
    case noMicrophone
    case unsupportedLanguage
    case noAudioFormat

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            if Self.launchedByAnotherProcess {
                return "macOS didn't ask for the microphone because Subnote was started by another app (such as Terminal or AgentConductor), so macOS checks that app's permission instead. Quit Subnote and open it from Finder, or allow the launching app in Microphone settings."
            }
            return "Subnote needs microphone access for voice edits. Turn on Subnote in System Settings › Privacy & Security › Microphone."
        case .noMicrophone:
            return "No microphone is available."
        case .unsupportedLanguage:
            return "On-device speech recognition does not support your language yet."
        case .noAudioFormat:
            return "The speech model could not be prepared. Try again."
        }
    }

    /// True when Subnote was spawned directly by another process (for example a shell or
    /// build tool) instead of being opened by Finder, Dock or `open`. In that case macOS
    /// asks the parent app for microphone permission, often silently refusing.
    static var launchedByAnotherProcess: Bool {
        getppid() != 1
    }

    static func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
final class VoiceInstructionRecognizer: ObservableObject {
    enum State: Equatable {
        case idle
        case preparing(String)
        case listening
        case finishing
    }

    @Published private(set) var state: State = .idle
    /// Finalized plus in-progress (volatile) text, updated live while the user speaks.
    @Published private(set) var transcript = ""
    /// Rough input level (0…1) for the listening indicator.
    @Published private(set) var level: Float = 0

    /// How long the transcript must stay unchanged after speech before the turn ends.
    var endOfSpeechDelay: TimeInterval = 1.6
    /// Ends the turn if nothing at all is heard for this long.
    var noSpeechTimeout: TimeInterval = 8

    var isListening: Bool { state == .listening }
    var isBusy: Bool { state != .idle }
    /// Keeps the microphone open across commands; each pause hands over one utterance.
    private(set) var isContinuous = false

    private var finalizedText = ""
    /// Audio before this time belongs to utterances already handed over.
    private var segmentStart = CMTime.zero
    private var lastResultEnd = CMTime.zero
    private var finalizedThrough = CMTime.zero
    private var awaitingTake = false
    private var volatileText = ""
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Error>?
    private var capture: MicrophoneCapture?
    private var silenceTask: Task<Void, Never>?
    private var listeningStartedAt = Date()
    private var lastTranscriptChange = Date()

    /// Starts listening. `onEndOfSpeech` fires when the speaker goes quiet: once, or in
    /// continuous mode after every utterance (call `takeUtterance()` to collect it).
    func start(
        contextualStrings: [String] = [],
        continuous: Bool = false,
        onEndOfSpeech: @escaping () -> Void
    ) async throws {
        guard state == .idle else { return }
        isContinuous = continuous
        finalizedText = ""
        volatileText = ""
        transcript = ""
        segmentStart = .zero
        lastResultEnd = .zero
        finalizedThrough = .zero
        awaitingTake = false
        level = 0
        state = .preparing("Preparing microphone…")

        do {
            try await Self.ensureMicrophoneAccess()

            let module = try await makeTranscriberModule()

            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                state = .preparing("Downloading speech model…")
                try await request.downloadAndInstall()
            }
            guard state != .idle else { return } // cancelled while preparing

            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
                throw VoiceInstructionError.noAudioFormat
            }

            let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
            let analyzer = SpeechAnalyzer(modules: [module])
            let hints = Array(contextualStrings.prefix(100))
            if !hints.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = hints
                try? await analyzer.setContext(context)
            }
            try await analyzer.prepareToAnalyze(in: format)
            try await analyzer.start(inputSequence: stream)

            let capture = MicrophoneCapture(targetFormat: format, continuation: continuation) { [weak self] level in
                Task { @MainActor in self?.level = level }
            }
            try capture.start()

            self.analyzer = analyzer
            self.inputContinuation = continuation
            self.capture = capture
            guard state != .idle else {
                await cancel()
                return
            }
            state = .listening
            listeningStartedAt = Date()
            lastTranscriptChange = Date()
            startSilenceWatch(onEndOfSpeech: onEndOfSpeech)
        } catch {
            await cancel()
            throw error
        }
    }

    /// Continuous mode: returns the utterance just spoken and starts a fresh one while
    /// the microphone stays open.
    func takeUtterance() async -> String {
        guard state == .listening, let analyzer else { return transcript }
        let cut = lastResultEnd
        if cut > finalizedThrough {
            // Ask for final (more accurate) text up to the pause, then wait briefly for it.
            try? await analyzer.finalize(through: cut)
            for _ in 0..<30 where finalizedThrough < cut {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        let text = transcript
        segmentStart = cut
        finalizedText = ""
        volatileText = ""
        transcript = ""
        lastTranscriptChange = Date()
        listeningStartedAt = Date()
        awaitingTake = false
        return text
    }

    /// Stops listening, waits for the final transcript and returns it.
    func finish() async -> String {
        guard state == .listening else { return transcript }
        state = .finishing
        silenceTask?.cancel()
        silenceTask = nil
        capture?.stop()
        capture = nil
        inputContinuation?.finish()
        inputContinuation = nil
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        _ = try? await resultsTask?.value
        let text = transcript
        tearDown()
        return text
    }

    /// Stops immediately and discards the transcript.
    func cancel() async {
        silenceTask?.cancel()
        silenceTask = nil
        capture?.stop()
        capture = nil
        inputContinuation?.finish()
        inputContinuation = nil
        resultsTask?.cancel()
        await analyzer?.cancelAndFinishNow()
        tearDown()
    }

    private func tearDown() {
        isContinuous = false
        awaitingTake = false
        analyzer = nil
        resultsTask = nil
        level = 0
        state = .idle
    }

    // MARK: Setup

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

    /// Prefers the newer SpeechTranscriber model; falls back to DictationTranscriber,
    /// which covers more languages and devices.
    private func makeTranscriberModule() async throws -> any SpeechModule {
        if SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: [],
                reportingOptions: [.volatileResults, .fastResults],
                attributeOptions: []
            )
            resultsTask = Task { [weak self] in
                for try await result in transcriber.results {
                    self?.handle(text: String(result.text.characters), isFinal: result.isFinal, range: result.range)
                }
            }
            return transcriber
        }

        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale.current) {
            let transcriber = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
            resultsTask = Task { [weak self] in
                for try await result in transcriber.results {
                    self?.handle(text: String(result.text.characters), isFinal: result.isFinal, range: result.range)
                }
            }
            return transcriber
        }

        throw VoiceInstructionError.unsupportedLanguage
    }

    // MARK: Results

    private func handle(text: String, isFinal: Bool, range: CMTimeRange) {
        let end = range.end
        if end.isNumeric {
            if end > lastResultEnd { lastResultEnd = end }
            if isFinal, end > finalizedThrough { finalizedThrough = end }
            // Late results for an utterance that was already handed over.
            if segmentStart > .zero, end <= segmentStart { return }
        }
        let piece = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            finalizedText = Self.join(finalizedText, piece)
            volatileText = ""
        } else {
            volatileText = piece
        }
        let combined = Self.join(finalizedText, volatileText)
        if combined != transcript {
            transcript = combined
            lastTranscriptChange = Date()
        }
    }

    private static func join(_ lhs: String, _ rhs: String) -> String {
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return lhs + " " + rhs
    }

    /// Ends the turn once the speaker pauses, so the agent runs hands-free.
    private func startSilenceWatch(onEndOfSpeech: @escaping () -> Void) {
        silenceTask?.cancel()
        silenceTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.state == .listening else { return }
                let now = Date()
                let heardSomething = !self.transcript.isEmpty
                let pausedAfterSpeech = heardSomething
                    && now.timeIntervalSince(self.lastTranscriptChange) >= self.endOfSpeechDelay
                if self.isContinuous {
                    // Never time out; hand over each utterance once and keep listening.
                    if pausedAfterSpeech, !self.awaitingTake {
                        self.awaitingTake = true
                        onEndOfSpeech()
                    }
                    continue
                }
                let heardNothing = !heardSomething
                    && now.timeIntervalSince(self.listeningStartedAt) >= self.noSpeechTimeout
                if pausedAfterSpeech || heardNothing {
                    onEndOfSpeech()
                    return
                }
            }
        }
    }
}

/// Captures microphone audio and converts it to the analyzer's format. Runs on the
/// audio thread, so it is deliberately not main-actor isolated.
nonisolated final class MicrophoneCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let targetFormat: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let onLevel: @Sendable (Float) -> Void
    private var converter: AVAudioConverter?
    private var isRunning = false

    init(
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        self.targetFormat = targetFormat
        self.continuation = continuation
        self.onLevel = onLevel
    }

    func start() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw VoiceInstructionError.noMicrophone
        }
        if inputFormat != targetFormat {
            converter = AVAudioConverter(from: inputFormat, to: targetFormat)
            guard converter != nil else { throw VoiceInstructionError.noAudioFormat }
        }

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        onLevel(Self.level(of: buffer))

        guard let converter else {
            continuation.yield(AnalyzerInput(buffer: buffer))
            return
        }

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
        if status != .error, output.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: output))
        }
    }

    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count {
            sum += samples[index] * samples[index]
        }
        let rms = (sum / Float(count)).squareRoot()
        // Map roughly -50 dB…0 dB onto 0…1.
        let decibels = 20 * log10(max(rms, 0.000_01))
        return min(max((decibels + 50) / 50, 0), 1)
    }
}
