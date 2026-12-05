//
//  SyncStatus.swift
//  SoSimple
//
//  Shared by the macOS and iOS targets. Tracks whether the outline file
//  has been saved and uploaded to iCloud, and renders a small indicator.
//

import Combine
import Foundation
import SwiftUI

enum SyncStatus: Equatable {
    case synced
    case saving
    case uploading
    case downloading
    case localOnly
    case error(String)

    var title: String {
        switch self {
        case .synced: return "Synced"
        case .saving: return "Saving…"
        case .uploading: return "Syncing…"
        case .downloading: return "Downloading…"
        case .localOnly: return "Not Synced"
        case .error: return "Sync Error"
        }
    }

    var systemImage: String {
        switch self {
        case .synced: return "checkmark.icloud"
        case .saving, .uploading: return "arrow.clockwise.icloud"
        case .downloading: return "icloud.and.arrow.down"
        case .localOnly: return "icloud.slash"
        case .error: return "exclamationmark.icloud"
        }
    }

    var detail: String {
        switch self {
        case .synced: return "All changes are saved to iCloud."
        case .saving: return "Saving your latest changes."
        case .uploading: return "Uploading changes to iCloud."
        case .downloading: return "Downloading changes from iCloud."
        case .localOnly: return "iCloud is unavailable. Changes are saved on this device only."
        case .error(let message): return message
        }
    }

    var tint: Color {
        switch self {
        case .synced: return .green
        case .saving, .uploading, .downloading: return .secondary
        case .localOnly: return .orange
        case .error: return .red
        }
    }

    var isInProgress: Bool {
        switch self {
        case .saving, .uploading, .downloading: return true
        default: return false
        }
    }
}

@MainActor
final class SyncStatusMonitor: ObservableObject {
    @Published private(set) var status: SyncStatus

    private let url: URL
    private var hasPendingLocalChanges = false
    private var lastSaveError: String?
    private var timer: Timer?

    init(url: URL) {
        self.url = url
        self.status = .synced
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
    }

    deinit {
        timer?.invalidate()
    }

    /// Call when the in-memory outline changed and a save is pending.
    func noteLocalChange() {
        hasPendingLocalChanges = true
        setStatus(.saving)
    }

    /// Call after the outline was written to disk.
    func noteSaved() {
        hasPendingLocalChanges = false
        lastSaveError = nil
        refresh()
    }

    func noteSaveFailed(_ error: Error) {
        hasPendingLocalChanges = false
        lastSaveError = "Couldn't save changes: \(error.localizedDescription)"
        refresh()
    }

    func refresh() {
        if let lastSaveError {
            setStatus(.error(lastSaveError))
            return
        }
        if hasPendingLocalChanges {
            setStatus(.saving)
            return
        }
        setStatus(Self.cloudStatus(for: url))
    }

    private func setStatus(_ newStatus: SyncStatus) {
        if status != newStatus {
            status = newStatus
        }
    }

    private static func cloudStatus(for url: URL) -> SyncStatus {
        let fileManager = FileManager.default
        guard fileManager.ubiquityIdentityToken != nil,
              fileManager.isUbiquitousItem(at: url) else {
            return .localOnly
        }

        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [
            .ubiquitousItemIsUploadedKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemUploadingErrorKey,
            .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemDownloadingErrorKey,
            .ubiquitousItemDownloadingStatusKey,
        ]
        guard let values = try? freshURL.resourceValues(forKeys: keys) else {
            return .localOnly
        }

        if let error = values.ubiquitousItemUploadingError {
            return .error("iCloud upload failed: \(error.localizedDescription)")
        }
        if let error = values.ubiquitousItemDownloadingError {
            return .error("iCloud download failed: \(error.localizedDescription)")
        }
        if values.ubiquitousItemIsDownloading == true {
            return .downloading
        }
        if values.ubiquitousItemIsUploading == true || values.ubiquitousItemIsUploaded == false {
            return .uploading
        }
        return .synced
    }
}

struct SyncStatusIndicator: View {
    @ObservedObject var monitor: SyncStatusMonitor
    var showsTitle = true

    var body: some View {
        let status = monitor.status
        HStack(spacing: 4) {
            Image(systemName: status.systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(status.tint)
                .symbolEffect(.pulse, isActive: status.isInProgress)
            if showsTitle {
                Text(status.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .help(status.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("iCloud sync status: \(status.title)")
        .accessibilityHint(status.detail)
    }
}
