//
//  AISettingsView.swift
//  SoSimple
//
//  Settings for the local Ollama model used by "Edit with AI": shows whether Ollama
//  is installed/running, whether the model is downloaded, and lets the user start
//  Ollama and download the model with live progress.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class OllamaSetupManager: ObservableObject {
    enum ServerStatus: Equatable {
        case checking
        case notInstalled
        case notRunning
        case starting
        case running(version: String)
    }

    enum ModelStatus: Equatable {
        case unknown
        case missing
        case installed
    }

    enum PullState: Equatable {
        case idle
        case pulling(status: String, completed: Int64, total: Int64)
        case finished
        case failed(String)
    }

    @Published private(set) var serverStatus: ServerStatus = .checking
    @Published private(set) var modelStatus: ModelStatus = .unknown
    @Published private(set) var pullState: PullState = .idle
    @Published private(set) var isInstalling = false
    @Published private(set) var log: [String] = []

    private var pullTask: Task<Void, Never>?

    private static let appBundleURL = URL(fileURLWithPath: "/Applications/Ollama.app")
    private static let binaryCandidates = [
        "/opt/homebrew/bin/ollama",
        "/usr/local/bin/ollama",
        "/Applications/Ollama.app/Contents/Resources/ollama"
    ]
    private static let brewCandidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    var model: String { OllamaNodeEditor.model }
    var baseURL: URL { OllamaNodeEditor.baseURL }

    var isPulling: Bool {
        if case .pulling = pullState { return true }
        return false
    }

    var isRunning: Bool {
        if case .running = serverStatus { return true }
        return false
    }

    var canInstallWithHomebrew: Bool { Self.brewPath != nil }

    private static var ollamaBinaryPath: String? {
        binaryCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static var brewPath: String? {
        brewCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: Status

    func refresh() async {
        if serverStatus != .starting {
            serverStatus = .checking
        }
        if let version = await fetchVersion() {
            serverStatus = .running(version: version)
            modelStatus = await isModelInstalled() ? .installed : .missing
        } else {
            let installed = Self.ollamaBinaryPath != nil
                || FileManager.default.fileExists(atPath: Self.appBundleURL.path)
            serverStatus = installed ? .notRunning : .notInstalled
            modelStatus = .unknown
        }
    }

    private func fetchVersion() async -> String? {
        struct VersionResponse: Decodable { let version: String }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/version"))
        request.timeoutInterval = 3
        guard
            let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return (try? JSONDecoder().decode(VersionResponse.self, from: data))?.version ?? "unknown"
    }

    private func isModelInstalled() async -> Bool {
        struct TagsResponse: Decodable {
            struct Model: Decodable { let name: String }
            let models: [Model]
        }
        var request = URLRequest(url: baseURL.appendingPathComponent("api/tags"))
        request.timeoutInterval = 5
        guard
            let (data, _) = try? await URLSession.shared.data(for: request),
            let tags = try? JSONDecoder().decode(TagsResponse.self, from: data)
        else { return false }
        let wanted = model.contains(":") ? model : model + ":latest"
        return tags.models.contains { $0.name == wanted || $0.name == model }
    }

    // MARK: Start / install

    func startOllama() async {
        serverStatus = .starting
        if FileManager.default.fileExists(atPath: Self.appBundleURL.path) {
            appendLog("$ open -a Ollama")
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: Self.appBundleURL, configuration: configuration)
        } else if let binary = Self.ollamaBinaryPath {
            appendLog("$ \(binary) serve")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["serve"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                appendLog("Could not start Ollama: \(error.localizedDescription)")
            }
        }

        for _ in 0..<20 {
            if await fetchVersion() != nil { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        serverStatus = .checking
        await refresh()
        if !isRunning {
            appendLog("Ollama did not start. Try running `ollama serve` in Terminal.")
        }
    }

    func installOllama() async {
        guard let brew = Self.brewPath else {
            NSWorkspace.shared.open(URL(string: "https://ollama.com/download")!)
            return
        }
        isInstalling = true
        defer { isInstalling = false }

        let status = await runStreaming(executable: brew, arguments: ["install", "ollama"])
        guard status == 0 else {
            appendLog("Homebrew install failed (exit \(status)).")
            await refresh()
            return
        }
        await startOllama()
    }

    /// Runs a command, streaming its output into `log`, and returns its exit status.
    private func runStreaming(executable: String, arguments: [String]) async -> Int32 {
        appendLog("$ \((URL(fileURLWithPath: executable).lastPathComponent)) \(arguments.joined(separator: " "))")
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            environment["PATH"] = defaultPath + ":" + (environment["PATH"] ?? "")
            environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            process.environment = environment

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in
                    text.split(whereSeparator: \.isNewline).forEach { self?.appendLog(String($0)) }
                }
            }
            process.terminationHandler = { process in
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: process.terminationStatus)
            }
            do {
                try process.run()
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                Task { @MainActor in self.appendLog("Could not run command: \(error.localizedDescription)") }
                continuation.resume(returning: -1)
            }
        }
    }

    // MARK: Model download

    func pullModel() {
        guard !isPulling else { return }
        let model = model
        pullState = .pulling(status: "Starting download…", completed: 0, total: 0)
        appendLog("$ ollama pull \(model)")

        pullTask = Task { [weak self] in
            await self?.performPull(model: model)
        }
    }

    func cancelPull() {
        pullTask?.cancel()
        pullTask = nil
        pullState = .idle
        appendLog("Download cancelled. Starting again resumes where it stopped.")
    }

    private func performPull(model: String) async {
        struct PullBody: Encodable {
            let model: String
            let stream: Bool
        }
        struct PullProgress: Decodable {
            let status: String?
            let total: Int64?
            let completed: Int64?
            let error: String?
        }

        var request = URLRequest(url: baseURL.appendingPathComponent("api/pull"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60 * 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(PullBody(model: model, stream: true))

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                var body = ""
                for try await line in bytes.lines { body += line }
                let message = (try? JSONDecoder().decode(PullProgress.self, from: Data(body.utf8)).error) ?? body
                throw NSError(domain: "Ollama", code: status, userInfo: [NSLocalizedDescriptionKey: message])
            }

            var lastStatus = ""
            for try await line in bytes.lines {
                guard let progress = try? JSONDecoder().decode(PullProgress.self, from: Data(line.utf8)) else { continue }
                if let error = progress.error {
                    throw NSError(domain: "Ollama", code: 0, userInfo: [NSLocalizedDescriptionKey: error])
                }
                let status = progress.status ?? lastStatus
                if status != lastStatus {
                    appendLog(status)
                }
                lastStatus = status
                pullState = .pulling(status: status, completed: progress.completed ?? 0, total: progress.total ?? 0)
            }

            guard !Task.isCancelled else { return }
            if lastStatus == "success" {
                pullState = .finished
                modelStatus = .installed
                appendLog("\(model) is ready.")
            } else {
                pullState = .failed("Download ended unexpectedly (\(lastStatus)).")
            }
        } catch {
            guard !Task.isCancelled else { return }
            let message = (error as? URLError)?.code == .cannotConnectToHost
                ? "Ollama is not running."
                : error.localizedDescription
            pullState = .failed(message)
            appendLog("Error: \(message)")
        }
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 300 {
            log.removeFirst(log.count - 300)
        }
    }
}

struct AISettingsView: View {
    @StateObject private var manager = OllamaSetupManager()
    @AppStorage("OllamaModel") private var modelOverride = ""
    @AppStorage("OllamaHost") private var hostOverride = ""
    @AppStorage("OllamaThink") private var thinksBeforeAnswering = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Ollama") {
                    serverStatusView
                }
                LabeledContent("Model") {
                    modelStatusView
                }
            } header: {
                Text("Local AI")
            } footer: {
                Text("The AI bar at the bottom of the editor runs on this Mac using Ollama. Nothing is sent to the cloud.")
                    .foregroundStyle(.secondary)
            }

            Section("Download") {
                pullSection
            }

            Section {
                Toggle("Think before answering", isOn: $thinksBeforeAnswering)
            } header: {
                Text("Accuracy")
            } footer: {
                Text("More reliable with vague or misspelled requests, but each edit takes about 2 seconds instead of under 1.")
                    .foregroundStyle(.secondary)
            }

            Section("Advanced") {
                TextField("Model", text: $modelOverride, prompt: Text(OllamaNodeEditor.defaultModel))
                TextField("Ollama address", text: $hostOverride, prompt: Text("http://127.0.0.1:11434"))
            }

            if !manager.log.isEmpty {
                Section("Activity") {
                    logView
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 420)
        .task {
            await manager.refresh()
        }
        .onChange(of: modelOverride) { _, _ in
            Task { await manager.refresh() }
        }
        .onChange(of: hostOverride) { _, _ in
            Task { await manager.refresh() }
        }
    }

    @ViewBuilder
    private var serverStatusView: some View {
        HStack(spacing: 8) {
            switch manager.serverStatus {
            case .checking:
                ProgressView().controlSize(.small)
                Text("Checking…").foregroundStyle(.secondary)
            case .starting:
                ProgressView().controlSize(.small)
                Text("Starting…").foregroundStyle(.secondary)
            case .running(let version):
                statusDot(.green)
                Text("Running (v\(version))")
            case .notRunning:
                statusDot(.orange)
                Text("Not running")
                Button("Start") {
                    Task { await manager.startOllama() }
                }
            case .notInstalled:
                statusDot(.red)
                Text("Not installed")
                if manager.isInstalling {
                    ProgressView().controlSize(.small)
                } else {
                    Button(manager.canInstallWithHomebrew ? "Install with Homebrew" : "Download Ollama…") {
                        Task { await manager.installOllama() }
                    }
                }
            }

            Button {
                Task { await manager.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Check again")
        }
    }

    @ViewBuilder
    private var modelStatusView: some View {
        HStack(spacing: 8) {
            Text(manager.model).font(.system(.body, design: .monospaced))
            switch manager.modelStatus {
            case .installed:
                statusDot(.green)
                Text("Downloaded")
            case .missing:
                statusDot(.orange)
                Text("Not downloaded")
            case .unknown:
                Text("—").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var pullSection: some View {
        switch manager.pullState {
        case .pulling(let status, let completed, let total):
            VStack(alignment: .leading, spacing: 6) {
                if total > 0 {
                    ProgressView(value: Double(completed), total: Double(total))
                    HStack {
                        Text(status).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("\(formatBytes(completed)) of \(formatBytes(total))")
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
                Button("Cancel", role: .cancel) {
                    manager.cancelPull()
                }
            }
        default:
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ollama pull \(manager.model)")
                        .font(.system(.body, design: .monospaced))
                    if case .failed(let message) = manager.pullState {
                        Text(message).font(.caption).foregroundStyle(.red)
                    } else if case .finished = manager.pullState {
                        Text("Download complete.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Downloads several GB the first time.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(manager.modelStatus == .installed ? "Update" : "Download") {
                    manager.pullModel()
                }
                .disabled(!manager.isRunning)
            }
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(manager.log.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
            }
            .frame(height: 120)
            .onChange(of: manager.log.count) { _, count in
                proxy.scrollTo(count - 1, anchor: .bottom)
            }
        }
    }

    private func statusDot(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 8, height: 8)
    }

    private func formatBytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}
