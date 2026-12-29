import SwiftUI
import TelegramKit

struct AccountView: View {
    let model: DriveModel

    @State private var apiID = ""
    @State private var apiHash = ""
    @State private var authorization = ""
    @State private var channelName = "TeleCloud Storage"
    @State private var channelID = ""
    @State private var selectedChannel: Int64?
    @State private var chooseExisting = false
    @State private var confirmFolderUpload = false
    @State private var confirmDisconnect = false

    var body: some View {
        Form {
            if DriveModel.folderMode {
                Section("Folder Upload") {
                    Text("Sign in to Telegram, choose a private channel, and select a folder on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            if model.sessionActive {
                authentication
                Section {
                    Button(DriveModel.folderMode && model.state == .ready ? "Sign Out" : "Close Setup") { Task { await model.closeLogin() } }
                        .disabled(model.operation != nil)
                }
            } else if model.configured {
                Section("Storage channel") {
                    LabeledContent("Channel", value: model.channelLabel ?? "TeleCloud")
                    if let id = model.settings.channel {
                        LabeledContent("Channel ID", value: id.formatted(.number.grouping(.never)))
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button("Test Connection") { Task { await model.testConnection() } }
                        Button("Reauthenticate") { Task { await model.resumeLogin() } }
                    }
                }
                .disabled(model.operation != nil)

                Section {
                    Button("Disconnect Account…", role: .destructive) { confirmDisconnect = true }
                        .disabled(model.operation != nil)
                }
            } else {
                Section {
                    TextField("API ID", text: $apiID, prompt: Text("Numeric API ID"))
                        .monospacedDigit()
                    SecureField("API hash", text: $apiHash, prompt: Text("32-character API hash"))
                        .onSubmit(startLogin)
                    HStack {
                        Button("Continue", action: startLogin)
                        .buttonStyle(.borderedProminent)
                        .disabled(apiID.isEmpty || apiHash.isEmpty)
                        if model.hasCredentials {
                            Button(DriveModel.folderMode ? "Resume Telegram Session" : "Resume Setup") { Task { await model.resumeLogin() } }
                        }
                    }
                } header: {
                    Text("Telegram API credentials")
                } footer: {
                    Link("Create Telegram API credentials at my.telegram.org", destination: URL(string: "https://my.telegram.org")!)
                }
                .disabled(model.operation != nil || (!model.available && !DriveModel.folderMode))
            }

            Section("Privacy") {
                Text(DriveModel.folderMode
                     ? "Folder Upload sends regular Telegram documents. Telegram cloud channels are not end-to-end encrypted."
                     : "Telegram cloud chats are not end-to-end encrypted. Enable client-side encryption before uploading files that require stronger confidentiality.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .alert("Start automatic uploads?", isPresented: $confirmFolderUpload) {
            Button("Cancel", role: .cancel) {}
            Button("Start Uploading") { model.startFolderUploads() }
        } message: {
            Text("TeleCloud will send existing and new files from “\(model.uploadFolder?.lastPathComponent ?? "")” to the private channel “\(model.uploadChannel?.title ?? "")” while the app is running.")
        }
        .alert("Disconnect Telegram?", isPresented: $confirmDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) { Task { await model.disconnect() } }
        } message: {
            Text("This removes TeleCloud from Finder and logs out of Telegram. Files in the storage channel are retained. macOS preserves local changes that have yet to sync.")
        }
    }

    @ViewBuilder private var authentication: some View {
        switch model.state {
        case .initializing:
            Section("Telegram") {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Opening Telegram session…").foregroundStyle(.secondary)
                }
            }
        case .phoneNumber:
            authorizationStep("Phone number", prompt: "+1234567890", contentType: .telephoneNumber)
        case .code:
            authorizationStep("Verification code", prompt: "Code from Telegram", contentType: .oneTimeCode)
        case .password:
            authorizationStep("Two-step verification", prompt: "Telegram password", contentType: .password, secure: true)
        case .ready:
            if DriveModel.folderMode {
                Section("Connection") {
                    Button("Test Telegram Connection") { Task { await model.checkFolderConnection() } }
                        .disabled(model.operation != nil)
                }
                if let channel = model.uploadChannel {
                    Section("Telegram destination") {
                        LabeledContent("Private channel", value: channel.title)
                    }
                    folderUploads
                } else {
                    chooseChannel
                }
            } else {
                chooseChannel
            }
        case .unsupported:
            Section("Unsupported sign-in method") {
                Text("Telegram requested an authentication step that TeleCloud cannot complete.")
                    .foregroundStyle(.secondary)
            }
        case .closed:
            Section("Session closed") {
                if DriveModel.folderMode {
                    Text("Telegram closed the session. Reconnect to resume using the saved session.")
                        .foregroundStyle(.secondary)
                    Button("Reconnect to Telegram") { Task { await model.resumeLogin() } }
                        .disabled(model.operation != nil || model.watchingFolder)
                } else {
                    Text("Close setup to start a new Telegram session.")
                        .foregroundStyle(.secondary)
                }
            }
        case .failed(let message):
            Section("Session unavailable") {
                Text(message).foregroundStyle(.secondary)
            }
        }
    }

    private func authorizationStep(
        _ title: String,
        prompt: String,
        contentType: NSTextContentType,
        secure: Bool = false
    ) -> some View {
        Section(title) {
            Group {
                if secure {
                    SecureField(prompt, text: $authorization)
                } else {
                    TextField(prompt, text: $authorization)
                }
            }
            .textContentType(contentType)
            .accessibilityLabel(title)
            .onSubmit(submitAuthorization)
            .id(title)

            Button("Continue", action: submitAuthorization)
                .buttonStyle(.borderedProminent)
                .disabled(authorization.isEmpty)
        }
        .disabled(model.operation != nil)
        .onDisappear { authorization = "" }
    }

    private var folderUploads: some View {
        Section {
            if let folder = model.uploadFolder {
                LabeledContent("Folder", value: folder.path)
            }
            Button("Choose Folder…") { model.chooseUploadFolder() }
                .disabled(model.watchingFolder || model.operation != nil)
            if model.watchingFolder {
                Button("Stop Uploading") { model.stopFolderUploads() }
            } else {
                Button("Start Uploading…") { confirmFolderUpload = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.uploadFolder == nil || model.operation != nil)
            }
            if let status = model.folderStatus { Text(status).foregroundStyle(.secondary) }
            if let error = model.folderSessionError { Text(error).foregroundStyle(.orange) }
        } header: {
            Text("Upload folder")
        } footer: {
            Text("TeleCloud watches visible files directly inside this folder while the app runs. It leaves originals in place and skips empty files, links, subfolders, and files over 2 GB.")
        }
    }

    private func startLogin() {
        guard model.operation == nil, !apiID.isEmpty, !apiHash.isEmpty else { return }
        let hash = apiHash
        apiHash = ""
        Task { await model.beginLogin(apiID: apiID, apiHash: hash) }
    }

    private func submitAuthorization() {
        guard !authorization.isEmpty, model.operation == nil else { return }
        let value = authorization
        authorization = ""
        Task { await model.submitAuthorization(value) }
    }

    @ViewBuilder private var existingChannels: some View {
        if let channels = model.channels {
            if channels.isEmpty {
                Text("No eligible private channels were found.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Private channel", selection: $selectedChannel) {
                    Text("Choose a channel").tag(Int64?.none)
                    ForEach(channels) { channel in
                        Text(channel.title).tag(Optional(channel.id))
                    }
                }
            }
        } else {
            Button("Find Private Channels") { Task { await model.loadChannels() } }
        }

        if let selectedChannel {
            Button("Use Selected Channel") {
                Task { await model.configure(channelID: String(selectedChannel), title: "") }
            }
            .buttonStyle(.borderedProminent)
        } else {
            TextField("Numeric channel ID", text: $channelID, prompt: Text("-100…"))
            Button("Use Channel ID") {
                Task { await model.configure(channelID: channelID, title: "") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(channelID.isEmpty)
        }
    }

    private var chooseChannel: some View {
        Section {
            if let channel = model.settings.channel {
                LabeledContent("Channel", value: model.channelLabel ?? channel.formatted(.number.grouping(.never)))
                Button("Reconnect Channel") {
                    Task { await model.configure(channelID: String(channel), title: "") }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Picker("Channel", selection: $chooseExisting) {
                    Text("Create private channel").tag(false)
                    Text("Use existing private channel").tag(true)
                }
                if chooseExisting {
                    existingChannels
                } else {
                    TextField("Channel name", text: $channelName)
                    Button("Create Channel") {
                        Task { await model.configure(channelID: nil, title: channelName) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(channelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("Private storage channel")
        } footer: {
            Text("Use a dedicated private channel where your Telegram account can post documents.")
        }
        .disabled(model.operation != nil)
    }
}
