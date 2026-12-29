import AppKit
import ServiceManagement
import SwiftUI
import TeleCloudCore

struct StorageView: View {
    let model: DriveModel
    @State private var confirmEviction = false

    var body: some View {
        Form {
            Section("Occupied storage") {
                LabeledContent("Remote storage", value: formatBytes(model.stats?.remoteBytes))
                LabeledContent("Local downloads", value: formatBytes(model.localBytes))
                LabeledContent("Pending uploads", value: formatBytes(model.stats?.pendingBytes))
                Button("Refresh Local Usage") { model.refreshLocalUsage() }
                    .disabled(!model.registered)
            }
            OnlineOnlySettings(model: model)
            Section {
                Button("Remove Local Downloads…") { confirmEviction = true }
                    .disabled(!model.registered)
            } footer: {
                Text("Remove eligible copies from this Mac now. Files stay in Telegram and open again from Finder.")
            }
        }
        .formStyle(.grouped)
        .disabled(model.operation != nil || !model.available)
        .alert("Remove local downloads?", isPresented: $confirmEviction) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Downloads") { Task { await model.evictDownloads() } }
        } message: {
            Text("This frees space on this Mac without deleting files from Telegram. Finder keeps each file’s name and size. Open files, offline files and changes awaiting sync stay on this Mac.")
        }
    }
}

struct StorageSettings: View {
    let model: DriveModel

    var body: some View {
        VStack(spacing: 0) {
            if model.available {
                StatusStrip(model: model)
                SettingsForm(model: model)
            } else {
                StorageUnavailableView(model: model)
            }
        }
        .frame(width: 520, height: 470)
        .task { model.refreshSnapshot() }
    }
}

struct SettingsForm: View {
    let model: DriveModel

    private func preference<Value>(_ keyPath: WritableKeyPath<DriveSettings, Value>) -> Binding<Value> {
        Binding(
            get: { model.settings[keyPath: keyPath] },
            set: { model.setPreference(keyPath, to: $0) }
        )
    }

    var body: some View {
        Form {
            Section("General") {
                Toggle("Launch TeleCloud at login", isOn: Binding(
                    get: { model.loginStatus == .enabled || model.loginStatus == .requiresApproval },
                    set: { value in Task { await model.setLaunchAtLogin(value) } }
                ))
                if model.loginStatus == .requiresApproval {
                    Button("Open Login Items Settings") { SMAppService.openSystemSettingsLoginItems() }
                }
            }

            Section {
                Toggle("Sync automatically", isOn: preference(\.automaticSync))
                Toggle("Pause synchronization", isOn: Binding(
                    get: { model.settings.paused },
                    set: { value in Task { await model.setPaused(value) } }
                ))
                .disabled(!model.configured || model.sessionActive)
                Picker("Metadata backups", selection: preference(\.backupFrequency)) {
                    Text("Manual").tag(BackupFrequency.manual)
                    Text("Hourly").tag(BackupFrequency.hourly)
                    Text("Daily").tag(BackupFrequency.daily)
                    Text("Weekly").tag(BackupFrequency.weekly)
                }
            } header: {
                Text("Synchronization")
            } footer: {
                Text("Automatic sync checks for changes and runs scheduled backups while TeleCloud is running. Finder can still transfer files on demand when automatic sync is off. Pause synchronization to stop new transfers.")
            }

            Section {
                Picker("Concurrent upload blocks", selection: preference(\.maxUploads)) {
                    ForEach(1...4, id: \.self) { Text($0.formatted()).tag($0) }
                }
                Picker("Concurrent download blocks", selection: preference(\.maxDownloads)) {
                    ForEach(1...4, id: \.self) { Text($0.formatted()).tag($0) }
                }
                Picker("Bandwidth limit", selection: preference(\.bandwidthLimit)) {
                    Text("Unlimited").tag(Int64(0))
                    ForEach(bandwidthOptions, id: \.self) { bytes in
                        Text("\(formatBytes(bytes))/s").tag(bytes)
                    }
                }
            } header: {
                Text("Transfers")
            } footer: {
                Text("Large files transfer in blocks. The limit sets an average speed shared by the blocks in each transfer.")
            }

            OnlineOnlySettings(model: model)

            Section {
                Toggle("Encrypt new uploads", isOn: Binding(
                    get: { model.settings.encryption },
                    set: { value in Task { await model.setEncryption(value) } }
                ))
                Button("Export Recovery Key…") { Task { await model.exportKey() } }
            } header: {
                Text("Client-side encryption")
            } footer: {
                Text("Keep a separate copy of your recovery key. Losing the key makes existing encrypted files unrecoverable.")
            }
        }
        .formStyle(.grouped)
        .disabled(model.operation != nil || !model.available)
    }

    private var bandwidthOptions: [Int64] {
        var options: Set<Int64> = [250_000, 500_000, 1_000_000, 2_000_000, 5_000_000,
                                   10_000_000, 25_000_000, 50_000_000, 100_000_000]
        if model.settings.bandwidthLimit > 0 { options.insert(model.settings.bandwidthLimit) }
        return options.sorted()
    }
}

private struct OnlineOnlySettings: View {
    let model: DriveModel

    var body: some View {
        Section {
            Picker("Remove local downloads", selection: Binding(
                get: { model.settings.evictionPolicy },
                set: { value in Task { await model.setEvictionPolicy(value) } }
            )) {
                Text("Immediately").tag(EvictionPolicy.immediate)
                Text("After 5 minutes").tag(EvictionPolicy.fiveMinutes)
                Text("After 30 minutes").tag(EvictionPolicy.thirtyMinutes)
                Text("After 24 hours").tag(EvictionPolicy.oneDay)
                Text("When cache exceeds limit").tag(EvictionPolicy.cacheSize)
            }
            if model.settings.evictionPolicy == .cacheSize {
                BudgetPicker(title: "Download cache limit", bytes: model.settings.downloadBudget,
                             save: model.setDownloadBudget)
            }
        } header: {
            Text("Online-only storage")
        } footer: {
            Text("After a verified upload or download, macOS can free the local copy. Opening the file in Finder downloads it again. Files in use, kept offline or awaiting sync stay on this Mac.")
        }
        Section {
            BudgetPicker(title: "Transfer staging limit", bytes: model.settings.cacheBudget,
                         save: model.setCacheBudget)
        } footer: {
            Text("The staging limit controls temporary space for a single transfer.")
        }
    }
}

struct RecoveryView: View {
    let model: DriveModel
    private static let cleanupLimit = 100
    @State private var confirmRecover = false
    @State private var confirmImport = false
    @State private var unusedBlocks: [Int64] = []
    @State private var confirmPurge = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Remote metadata", value: model.channelLabel ?? "No channel configured")
                Button("Back Up Metadata Now") { Task { await model.backUpMetadata() } }
                    .disabled(model.isBusyOrCannotSync)
                Button("Rebuild Local Metadata…") { confirmRecover = true }
                    .disabled(model.isBusyOrCannotSync)
            } header: {
                Text("Telegram metadata")
            } footer: {
                Text("Recovery uses the newest snapshot and subsequent changes in your private storage channel.")
            }
            Section {
                Button("Export Recovery Key…") { Task { await model.exportKey() } }
                Button("Import Recovery Key…") { confirmImport = true }
            } header: {
                Text("Encryption key")
            } footer: {
                Text("Store this key separately from the Telegram channel. On a fresh installation, import it before enabling encryption or recovering your encrypted files.")
            }
            Section {
                Button("Check for Unused Blocks…") {
                    Task {
                        unusedBlocks = await model.orphanedBlocks()
                        confirmPurge = !unusedBlocks.isEmpty
                    }
                }
                .disabled(model.isBusyOrCannotSync)
            } header: {
                Text("Telegram storage cleanup")
            } footer: {
                Text("Check for uploaded blocks that no file needs. You’ll review the count before deleting anything from Telegram. To free space on this Mac, use Remove Local Downloads in Storage.")
            }
        }
        .formStyle(.grouped)
        .disabled(model.operation != nil || !model.available)
        .alert("Rebuild local metadata?", isPresented: $confirmRecover) {
            Button("Cancel", role: .cancel) {}
            Button("Rebuild") { Task { await model.recover() } }
        } message: {
            Text("TeleCloud will read the storage channel’s saved metadata and rebuild the local index. Finish any pending uploads before continuing.")
        }
        .alert("Import an encryption key?", isPresented: $confirmImport) {
            Button("Cancel", role: .cancel) {}
            Button("Choose Recovery Key…") { Task { await model.importKey() } }
        } message: {
            Text("Choose the recovery key that belongs to this drive.")
        }
        .alert("Permanently delete unused blocks?", isPresented: $confirmPurge, presenting: unusedBlocks) { ids in
            Button("Cancel", role: .cancel) {}
            Button("Delete from Telegram", role: .destructive) {
                let confirmed = Array(ids.prefix(Self.cleanupLimit))
                Task { await model.purgeOrphans(confirmed) }
            }
        } message: { ids in
            if ids.count > Self.cleanupLimit {
                Text("TeleCloud will delete the first \(Self.cleanupLimit) of \(ids.count.formatted()) unused blocks from Telegram. This cannot be undone. Check again to review the rest.")
            } else if ids.count == 1 {
                Text("TeleCloud will delete 1 unused block from Telegram. This cannot be undone.")
            } else {
                Text("TeleCloud will delete \(ids.count.formatted()) unused blocks from Telegram. This cannot be undone.")
            }
        }
    }
}

private struct BudgetPicker: View {
    let title: String
    let bytes: Int64
    let save: (Int64) async -> Void
    @State private var custom = false
    @State private var gigabytes = ""

    private static let presets: [Int64] = [5, 10, 20, 50]
    private static let decimalGB: Int64 = 1_000_000_000

    var body: some View {
        Picker(title, selection: Binding(
            get: { selectedPreset },
            set: { choice in
                custom = choice == 0
                if choice > 0 { Task { await save(choice * Self.decimalGB) } }
            }
        )) {
            ForEach(Self.presets, id: \.self) { size in
                Text("\(size) GB").tag(size)
            }
            Text("Custom").tag(Int64(0))
        }
        if selectedPreset == 0 {
            HStack {
                TextField("Custom limit in GB", text: $gigabytes, prompt: Text(formatBytes(bytes)))
                    .accessibilityLabel("\(title) in GB")
                    .onSubmit(apply)
                Button("Apply", action: apply)
                    .disabled(customBudget == nil)
            }
        }
    }

    private var selectedPreset: Int64 {
        let size = bytes / Self.decimalGB
        guard !custom, bytes % Self.decimalGB == 0, Self.presets.contains(size) else { return 0 }
        return size
    }

    private var customBudget: Int64? {
        guard let size = Int64(gigabytes.trimmingCharacters(in: .whitespacesAndNewlines)),
              size > 0, size <= Int64.max / Self.decimalGB else { return nil }
        return size * Self.decimalGB
    }

    private func apply() {
        guard let bytes = customBudget else { return }
        Task {
            await save(bytes)
            custom = false
            gigabytes = ""
        }
    }
}
