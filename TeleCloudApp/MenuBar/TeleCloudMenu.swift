import AppKit
import SwiftUI

struct TeleCloudMenu: View {
    let model: DriveModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("TeleCloud").font(.headline)
            LabeledContent("Telegram", value: model.connectionLabel)
            LabeledContent("Synchronization", value: model.syncLabel)
            if let stats = model.stats, stats.pendingUploads > 0 {
                Label("\(stats.pendingUploads) pending · \(formatBytes(stats.pendingBytes))", systemImage: "arrow.up")
                    .foregroundStyle(.secondary)
            }
            if !model.queuedDownloads.isEmpty {
                Label("\(model.queuedDownloads.count) pending", systemImage: "arrow.down")
                    .foregroundStyle(.secondary)
            }
            if let progress = model.uploadProgress {
                TransferProgressView(title: "Uploading", progress: progress)
            }
            if let progress = model.downloadProgress {
                TransferProgressView(title: "Downloading", progress: progress)
            }
            if let operation = model.operation {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(operation).font(.callout)
                }
            } else if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            if model.available {
                Button("Open in Finder") { Task { await model.openFinder() } }
                    .disabled(!model.registered || model.operation != nil)
                Button(model.settings.paused ? "Resume Synchronization" : "Pause Synchronization") {
                    Task { await model.setPaused(!model.settings.paused) }
                }
                .disabled(!model.configured || model.operation != nil || model.sessionActive)
            }
            Button(model.available || DriveModel.folderMode ? "Open TeleCloud" : "View Storage Issue…") {
                openWindow(id: TeleCloudApp.mainWindowID)
                NSApp.activate()
            }
            Button("Open Settings…") {
                openSettings()
                NSApp.activate()
            }
            .disabled(!model.available)
            Divider()
            Button("Quit TeleCloud") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .padding(16)
        .frame(width: 320)
        .buttonStyle(.link)
        .task {
            await model.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { model.refreshSnapshot() }
            }
        }
    }
}
