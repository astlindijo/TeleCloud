import SwiftUI

struct MainWindow: View {
    @Bindable var model: DriveModel

    var body: some View {
        Group {
            if DriveModel.folderMode {
                VStack(spacing: 0) {
                    StatusStrip(model: model)
                    AccountView(model: model)
                }
                .navigationTitle("TeleCloud")
            } else if model.available {
                drive
            } else {
                StorageUnavailableView(model: model)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                Text("Created by Astlin Dijo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
            }
            .background(.bar)
        }
        .frame(minWidth: 680, minHeight: 460)
    }

    private var drive: some View {
        NavigationSplitView {
            List(DriveModel.Section.allCases, selection: $model.section) { section in
                Label(section.rawValue, systemImage: section.icon)
                    .tag(section)
            }
            .navigationTitle("TeleCloud")
            .navigationSplitViewColumnWidth(min: 176, ideal: 196, max: 250)
            .safeAreaInset(edge: .bottom, alignment: .leading) {
                Label(model.connectionLabel, systemImage: model.configured ? "checkmark.circle" : "circle.dotted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
            }
        } detail: {
            VStack(spacing: 0) {
                StatusStrip(model: model)
                detail
            }
            .navigationTitle((model.section ?? .overview).rawValue)
            .toolbar {
                ToolbarItem {
                    Button {
                        Task { await model.openFinder() }
                    } label: {
                        Label("Open in Finder", systemImage: "folder")
                    }
                    .disabled(!model.registered || model.operation != nil)
                    .keyboardShortcut("o", modifiers: .command)
                }
            }
        }
        .task {
            await model.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { model.refreshSnapshot() }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.section ?? .overview {
        case .overview:
            OverviewView(model: model)
        case .activity:
            List {
                if model.activity.isEmpty {
                    Text("No file changes yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(model.activity, id: \.revision) { change in
                        ActivityRow(
                            name: change.item.name,
                            symbol: change.item.deleted ? "trash" : (change.item.isFolder ? "folder" : "doc"),
                            time: change.item.modified
                        )
                    }
                }
            }
        case .transfers:
            TransfersView(model: model)
        case .storage:
            StorageView(model: model)
        case .settings:
            SettingsForm(model: model)
        case .account:
            AccountView(model: model)
        case .recovery:
            RecoveryView(model: model)
        }
    }
}

struct StorageUnavailableView: View {
    let model: DriveModel
    @State private var lastChecked: Date?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 42))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                switch model.startupIssue {
                case .provisioning:
                    Text("Shared storage unavailable").font(.title2.bold())
                    Text("TeleCloud and its Finder extension need access to the same App Group before you can sign in.")
                    GroupBox {
                        VStack(spacing: 8) {
                            diagnostic("App Group", key: "TeleCloudAppGroup")
                            Divider()
                            diagnostic("Keychain group", key: "TeleCloudKeychainGroup")
                        }
                        .padding(6)
                    }
                    Text("Install a signed build of TeleCloud. If you’re building in Xcode, choose the same team for both targets in Signing & Capabilities. Match their App Groups and Keychain Sharing entries, then rebuild and reopen the app.")
                        .foregroundStyle(.secondary)
                case .storage(let reason):
                    Text("Can’t open TeleCloud storage").font(.title2.bold())
                    Text(reason).textSelection(.enabled)
                    Text("Check available disk space and access to your shared container, then try again.")
                        .foregroundStyle(.secondary)
                case nil:
                    EmptyView()
                }
                HStack {
                    Button("Check Again") {
                        model.openStorage()
                        lastChecked = .now
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    if let lastChecked {
                        Text("Checked at \(lastChecked.formatted(date: .omitted, time: .standard))")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private func diagnostic(_ title: String, key: String) -> some View {
        let value = Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
        return LabeledContent(title) {
            Text(value.isEmpty ? "Missing identifier" : value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
    }
}

private struct OverviewView: View {
    let model: DriveModel

    var body: some View {
        Form {
            Section("Drive") {
                LabeledContent("Telegram", value: model.channelLabel ?? model.connectionLabel)
                LabeledContent("Synchronization", value: model.syncLabel)

                if model.configured {
                    if model.registered {
                        Button("Open TeleCloud in Finder") { Task { await model.openFinder() } }
                            .buttonStyle(.borderedProminent)
                        Button("Sync Now") { Task { await model.syncNow() } }
                            .disabled(model.isBusyOrCannotSync || model.uploadSuspended)
                            .keyboardShortcut("r", modifiers: .command)
                    } else {
                        Button("Register with Finder") { Task { await model.register() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("Set Up Telegram") { model.section = .account }
                        .buttonStyle(.borderedProminent)
                }
            }

            Section("Usage") {
                LabeledContent("Remote files", value: model.stats?.files.formatted() ?? "—")
                LabeledContent("Remote storage", value: formatBytes(model.stats?.remoteBytes))
                LabeledContent("Local downloads", value: formatBytes(model.localBytes))
                LabeledContent("Pending uploads", value: model.stats?.pendingUploads.formatted() ?? "—")
                LabeledContent("Pending downloads", value: model.queuedDownloads.count.formatted())
                LabeledContent("Active downloads", value: model.downloadProgress?.files?.formatted()
                               ?? (model.downloadProgress == nil ? "None" : "In progress"))
            }

            if !model.activity.isEmpty {
                Section("Recent activity") {
                    ForEach(model.activity.prefix(4), id: \.revision) { change in
                        ActivityRow(
                            name: change.item.name,
                            symbol: change.item.deleted ? "trash" : (change.item.isFolder ? "folder" : "doc"),
                            time: change.item.modified
                        )
                    }
                    Button("View Activity") { model.section = .activity }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.operation != nil)
    }
}

private struct TransfersView: View {
    let model: DriveModel

    var body: some View {
        Form {
            Section {
                if let progress = model.uploadProgress {
                    TransferProgressView(title: "Uploading", progress: progress)
                }
                LabeledContent("Pending files", value: model.stats?.pendingUploads.formatted() ?? "—")
                LabeledContent("Pending data", value: formatBytes(model.stats?.pendingBytes))
                if let error = model.retryError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                if model.uploadSuspended {
                    Label("Upload stopped. Retry to resume synchronization.", systemImage: "pause.circle")
                }
                if (model.stats?.pendingUploads ?? 0) > 0 || model.uploadSuspended {
                    HStack {
                        Button("Retry Upload") { Task { await model.syncNow(resumeUpload: true) } }
                            .disabled(model.isBusyOrCannotSync)
                        if !model.uploadSuspended {
                            Button("Cancel Upload") { model.cancelUpload() }
                        }
                    }
                }
            } header: {
                Text("Uploads")
            } footer: {
                if (model.stats?.pendingUploads ?? 0) > 0 {
                    Text("Canceling stops the upload after the current blocks finish. Your changes stay on this Mac for retry.")
                }
            }
            Section {
                if let progress = model.downloadProgress {
                    TransferProgressView(title: "Downloading", progress: progress)
                } else if model.queuedDownloads.isEmpty {
                    Text("Finder downloads file contents when you open a file or choose Download Now.")
                        .foregroundStyle(.secondary)
                }
                if let error = model.downloadRetryError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                }
                ForEach(model.queuedDownloads, id: \.id) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                            Text(formatBytes(item.size)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Retry") { Task { await model.retryDownload(item.id) } }
                            .accessibilityLabel("Retry download of \(item.name)")
                            .disabled(model.isBusyOrCannotSync || !model.registered)
                        Button("Cancel") { model.cancelDownload(item.id) }
                            .accessibilityLabel("Cancel download of \(item.name)")
                    }
                }
            } header: {
                Text("Downloads")
            } footer: {
                if !model.queuedDownloads.isEmpty {
                    Text("Canceling stops the download after the current blocks finish. The file stays in Telegram. Open it again in Finder to download it.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct TransferProgressView: View {
    let title: String
    let progress: DriveModel.TransferState

    var body: some View {
        if progress.total > 0 {
            ProgressView(value: Double(max(0, min(progress.completed, progress.total))), total: Double(progress.total)) {
                Text(title)
            } currentValueLabel: {
                Text("\(formatBytes(progress.completed)) of \(formatBytes(progress.total))")
            }
        } else {
            ProgressView(title)
        }
    }
}

private struct ActivityRow: View {
    let name: String
    let symbol: String
    let time: Date

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Label(name, systemImage: symbol)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 12)
            Text(time, style: .relative)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct StatusStrip: View {
    let model: DriveModel

    var body: some View {
        if let operation = model.operation {
            HStack {
                ProgressView().controlSize(.small)
                Text(operation)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        } else if let error = model.error {
            banner(error, icon: "exclamationmark.triangle", color: .orange) { model.error = nil }
        } else if let notice = model.notice {
            banner(notice, icon: "checkmark.circle", color: .accentColor) { model.notice = nil }
        }
    }

    private func banner(_ text: String, icon: String, color: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Label {
                Text(text).textSelection(.enabled)
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .accessibilityLabel("Dismiss message")
        }
        .font(.callout)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

@MainActor
func formatBytes(_ bytes: Int64?) -> String {
    guard let bytes else { return "—" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
}

extension DriveModel {
    var isBusyOrCannotSync: Bool { operation != nil || sessionActive || !configured || settings.paused }
}
