//
//  DraftListening.swift
//  SoSimple
//
//  Always-on listening for Drafts, shared by the Mac and iPhone apps: the microphone is
//  cut into utterances at pauses, and each one is handed over as a WAV file for
//  transcription.
//

import AVFoundation
import Combine
import Foundation

enum DraftListenerError: LocalizedError, Equatable {
    case microphoneDenied
    case noMicrophone
    case noAudioFormat

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            #if os(macOS)
            return "Subnote needs microphone access for Drafts. Turn on Subnote in System Settings › Privacy & Security › Microphone."
            #else
            return "Subnote needs microphone access for Drafts. Turn it on in Settings › Subnote."
            #endif
        case .noMicrophone:
            return "No microphone is available."
        case .noAudioFormat:
            return "The microphone couldn't be prepared. Try again."
        }
    }
}

// MARK: - Utterance capture

/// Records the microphone as utterances. In push-to-talk mode (the default) everything
/// between start and stop is one utterance; otherwise speech is cut at pauses (simple
/// voice activity detection on the input level). Runs on the audio thread, so it is
/// deliberately not main-actor isolated.
nonisolated final class UtteranceCapture: @unchecked Sendable {
    static let sampleRate: Double = 16_000

    /// Silence that ends an utterance.
    var endOfUtteranceSilence: Double = 1.4
    /// Shorter bursts (a cough, a click) are dropped.
    var minimumSpeech: Double = 0.35
    /// Long recordings are cut here so each upload stays well under OpenAI's 25 MB limit.
    var maximumUtterance: Double = 600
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
    /// Cut at pauses instead of keeping the whole recording as one utterance.
    private let splitsAtPauses: Bool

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
        splitsAtPauses: Bool = false,
        onLevel: @escaping @Sendable (Float, Bool) -> Void,
        onUtterance: @escaping @Sendable ([Float]) -> Void
    ) {
        self.splitsAtPauses = splitsAtPauses
        self.onLevel = onLevel
        self.onUtterance = onUtterance
    }

    func start() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw DraftListenerError.noMicrophone
        }
        converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        guard converter != nil else { throw DraftListenerError.noAudioFormat }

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
        if flush, isInUtterance || (!splitsAtPauses && !utterance.isEmpty) { finishUtterance() }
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

        if !splitsAtPauses {
            // Push to talk: keep everything until stopped. Pauses don't split it.
            utterance.append(contentsOf: samples)
            if isLoud {
                voicedSeconds += duration
            } else {
                noiseFloor += 0.05 * (decibels - noiseFloor)
                noiseFloor = min(max(noiseFloor, -75), -35)
            }
            onLevel(min(max((decibels + 55) / 50, 0), 1), isLoud)
            if Double(utterance.count) / Self.sampleRate >= maximumUtterance {
                finishUtterance()
            }
            return
        }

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

/// Push to talk for Drafts: `start` turns the microphone on, `stop` turns it off and
/// hands over what was said as one WAV file.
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

    func start(splitsAtPauses: Bool = false) async {
        guard capture == nil, !isStarting else { return }
        isStarting = true
        stopRequested = false
        defer { isStarting = false }
        do {
            try await Self.ensureMicrophoneAccess()
            guard !stopRequested else { return }
            let reference = WeakReference(listener: self)
            let capture = UtteranceCapture(
                splitsAtPauses: splitsAtPauses,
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
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            #endif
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
        let wasCapturing = capture != nil
        capture?.stop(flush: flush)
        capture = nil
        #if os(iOS)
        if wasCapturing {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #else
        _ = wasCapturing
        #endif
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
            throw DraftListenerError.microphoneDenied
        default:
            throw DraftListenerError.microphoneDenied
        }
    }
}
