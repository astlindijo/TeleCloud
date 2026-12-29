import Foundation

extension TelegramSession {
    /// Permanent cleanup only. The caller must recheck orphan status under the
    /// drive mutation lock and obtain confirmation before passing any IDs.
    public func deleteDocuments(channel: Int64, messages: [Int64]) async throws {
        guard !messages.isEmpty else { return }
        guard messages.allSatisfy({ $0 > 0 }), Set(messages).count == messages.count else {
            throw TelegramError.documentUnavailable
        }
        try await waitUntilConnected()
        guard try await privateChannel(id: channel).id == channel else { throw TelegramError.invalidChannel }

        // A missing message can be null in getMessages. Validate every position
        // and permission before sending any destructive request.
        for start in stride(from: 0, to: messages.count, by: 100) {
            let ids = Array(messages[start...].prefix(100))
            let response = try await request("getMessages", fields: ["chat_id": channel, "message_ids": ids])
            let records = response.objects("messages")
            guard response.type == "messages", records.count == ids.count else { throw TelegramError.documentUnavailable }
            for (id, record) in zip(ids, records) {
                guard record.integer("chat_id") == channel, let document = Self.document(from: record),
                      document.id == id, document.isCleanupCandidate else { throw TelegramError.documentUnavailable }
                let properties = try await request("getMessageProperties", fields: ["chat_id": channel, "message_id": id])
                guard properties.type == "messageProperties", properties.bool("can_be_deleted_for_all_users") else {
                    throw TelegramError.documentUnavailable
                }
            }
        }
        let result = try await request("deleteMessages", fields: [
            "chat_id": channel, "message_ids": messages, "revoke": true
        ], requiresConnection: true)
        guard result.type == "ok" else { throw TelegramError.unexpectedResponse }
    }

    private static func isConfirmedBlock(_ message: TDJSONObject, caption: String, filename: String) -> Bool {
        guard message.type == "message", message.bool("is_channel_post"), message.bool("is_outgoing"),
              message.object("sending_state") == nil, message.object("scheduling_state") == nil,
              message.object("forward_info") == nil, !message.bool("is_pinned") else { return false }
        let parts = caption.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "telecloud-v1", parts[1] == "block",
              let operation = UUID(uuidString: String(parts[2])), operation.uuidString == parts[2],
              let index = UInt(parts[3]), String(index) == parts[3] else { return false }
        return filename == "telecloud-block-\(index).bin"
    }

    public func createPrivateChannel(title: String) async throws -> TelegramChannel {
        try await waitUntilReady()
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 128 else { throw TelegramError.invalidChannel }
        let chat = try await request("createNewSupergroupChat", fields: [
            "title": name,
            "is_channel": true,
            "description": "Private document storage for TeleCloud",
            "message_auto_delete_time": 0
        ])
        return try await validateChannel(chat)
    }

    public func privateChannel(id: Int64) async throws -> TelegramChannel {
        try await waitUntilReady()
        let chat: TDJSONObject
        do {
            chat = try await request("getChat", fields: ["chat_id": id])
        } catch TelegramError.rejected(code: 400) {
            // After a fresh login, ask TDLib to discover chats before trying the ID
            // again. Telegram channel IDs can be unknown to the local chat cache.
            try await loadChannelLists()
            do {
                chat = try await request("getChat", fields: ["chat_id": id])
            } catch TelegramError.rejected(code: 400) {
                throw TelegramError.invalidChannel
            }
        }
        return try await validateChannel(chat)
    }

    public func privateChannels() async throws -> [TelegramChannel] {
        try await waitUntilReady()
        try await loadChannelLists()
        var channels: [Int64: TelegramChannel] = [:]
        for list in ["chatListMain", "chatListArchive"] {
            let chats = try await request("getChats", fields: ["chat_list": ["@type": list], "limit": 100])
            let ids = chats.fields["chat_ids"] as? [Int64] ?? []
            for id in ids {
                let chat = try await request("getChat", fields: ["chat_id": id])
                do {
                    channels[id] = try await validateChannel(chat)
                } catch TelegramError.invalidChannel {
                    continue
                } catch TelegramError.channelNotPrivate {
                    continue
                } catch TelegramError.channelReadOnly {
                    continue
                } catch TelegramError.channelHasAutoDelete {
                    continue
                }
            }
        }
        return channels.values.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func loadChannelLists() async throws {
        for list in ["chatListMain", "chatListArchive"] {
            do {
                _ = try await request("loadChats", fields: ["chat_list": ["@type": list], "limit": 100])
            } catch TelegramError.rejected(code: 404) {
                // TDLib uses 404 to indicate that the chat list is fully loaded.
            }
        }
    }

    private func validateChannel(_ chat: TDJSONObject) async throws -> TelegramChannel {
        guard chat.type == "chat", let id = chat.integer("id"), let title = chat.string("title"),
              let type = chat.object("type"), type.type == "chatTypeSupergroup", type.bool("is_channel"),
              let groupID = type.integer("supergroup_id") else { throw TelegramError.invalidChannel }
        guard (chat.integer("message_auto_delete_time") ?? 0) == 0 else { throw TelegramError.channelHasAutoDelete }
        let group = try await request("getSupergroup", fields: ["supergroup_id": groupID])
        guard (group.object("usernames")?.fields["active_usernames"] as? [String] ?? []).isEmpty else {
            throw TelegramError.channelNotPrivate
        }
        let status = group.object("status")
        let creator = status?.type == "chatMemberStatusCreator" && status?.bool("is_member") == true
        let administrator = status?.type == "chatMemberStatusAdministrator"
            && status?.object("rights")?.bool("can_post_messages") == true
        guard creator || administrator else { throw TelegramError.channelReadOnly }
        return TelegramChannel(id: id, title: title)
    }

    public func upload(channel: Int64, file: URL, tag: String) async throws -> Int64 {
        try await uploadDocument(at: file, to: channel, caption: tag)
    }

    public func download(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64? = nil) async throws {
        try await downloadDocument(messageID: message, from: channel, to: destination, maximumBytes: maximumBytes)
    }

    public func list(channel: Int64, prefix: String) async throws -> [Int64] {
        var ids: [Int64] = []
        var before: Int64? = nil
        repeat {
            let page = try await documentHistory(in: channel, before: before)
            ids.append(contentsOf: page.documents.lazy.filter { $0.caption.hasPrefix(prefix) }.map(\.id))
            before = page.nextBefore
        } while before != nil
        return Array(ids.reversed())
    }

    public func find(channel: Int64, tag: String) async throws -> Int64? {
        try await waitUntilConnected()
        sendsAwaitingConfirmation += 1
        defer {
            sendsAwaitingConfirmation -= 1
            if sendsAwaitingConfirmation == 0 { sendResults.removeAll() }
        }
        var before: Int64? = nil
        repeat {
            let messages = try await history(in: channel, before: before, limit: 100)
            for message in messages {
                guard let document = Self.document(from: message), document.caption == tag else { continue }
                switch message.object("sending_state")?.type {
                case nil: return document.id
                case "messageSendingStatePending":
                    // A previous attempt may have returned while TDLib still owned
                    // the upload. Let it finish instead of sending a second copy.
                    return try await waitForSend(PendingMessage(channel: channel, id: document.id))
                default: continue
                }
            }
            before = messages.last?.integer("id")
        } while before != nil
        return nil
    }

    public func documentHistory(in channel: Int64, before: Int64? = nil, limit: Int = 100) async throws -> TelegramDocumentPage {
        try await waitUntilConnected()
        let messages = try await history(in: channel, before: before, limit: limit)
        let documents = messages.compactMap { message in
            message.object("sending_state") == nil ? Self.document(from: message) : nil
        }
        return TelegramDocumentPage(documents: documents, nextBefore: messages.last?.integer("id"))
    }

    private func history(in channel: Int64, before: Int64?, limit: Int) async throws -> [TDJSONObject] {
        let result = try await request("getChatHistory", fields: [
            "chat_id": channel,
            "from_message_id": before ?? 0,
            "offset": 0,
            "limit": min(100, max(1, limit)),
            "only_local": false
        ])
        guard result.type == "messages" else { throw TelegramError.unexpectedResponse }
        return result.objects("messages").filter { message in
            guard let id = message.integer("id") else { return false }
            return before.map { id < $0 } ?? true
        }
    }

    public func uploadDocument(
        at file: URL,
        to channel: Int64,
        caption: String,
        progress: TelegramTransferProgress? = nil
    ) async throws -> Int64 {
        try await waitUntilConnected()
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let fileSize = attributes.fileSize, fileSize > 0 else { throw TelegramError.documentUnavailable }

        sendsAwaitingConfirmation += 1
        defer {
            sendsAwaitingConfirmation -= 1
            if sendsAwaitingConfirmation == 0 { sendResults.removeAll() }
        }

        let initialMessage = try await request("sendMessage", fields: [
            "chat_id": channel,
            "input_message_content": [
                "@type": "inputMessageDocument",
                "document": [
                    "@type": "inputDocument",
                    "document": ["@type": "inputFileLocal", "path": file.path],
                    "disable_content_type_detection": true
                ] as [String: Any],
                "caption": ["@type": "formattedText", "text": caption, "entities": []] as [String: Any]
            ] as [String: Any]
        ], requiresConnection: true)
        guard initialMessage.type == "message", let id = initialMessage.integer("id") else {
            throw TelegramError.unexpectedResponse
        }

        if let failure = initialMessage.object("sending_state")?.object("error") {
            let error = failure.error
            enforceRateLimit(for: error)
            throw error
        }
        guard initialMessage.object("sending_state") != nil else {
            progress?(Int64(fileSize), Int64(fileSize))
            return id
        }

        let pending = PendingMessage(channel: channel, id: id)
        let rawFile = Self.documentFile(from: initialMessage)
        let fileID = rawFile?.integer("id")
        let observer = UUID()
        if let progress, let fileID {
            let total = Int64(fileSize)
            transferObservers[fileID, default: [:]][observer] = { file in
                let uploaded = file.object("remote")?.integer("uploaded_size") ?? 0
                progress(min(uploaded, total), total)
            }
        }
        defer {
            if let fileID { removeTransferObserver(observer, fileID: fileID) }
            sendResults.removeValue(forKey: pending)
        }

        let confirmed = try await waitForSend(pending)
        progress?(Int64(fileSize), Int64(fileSize))
        return confirmed
    }

    /// Read bytes from Telegram for comparison against a staged upload.
    /// The caller must release the disposable inputFileLocal path after send confirmation.
    public func downloadVerifiedCopy(channel: Int64, message: Int64, to destination: URL, maximumBytes: Int64) async throws {
        try await receiveDocument(messageID: message, from: channel, to: destination, maximumBytes: maximumBytes,
                                  requireRemote: true, progress: nil)
    }

    public func downloadDocument(
        messageID: Int64,
        from channel: Int64,
        to destination: URL,
        maximumBytes: Int64? = nil,
        progress: TelegramTransferProgress? = nil
    ) async throws {
        try await receiveDocument(messageID: messageID, from: channel, to: destination, maximumBytes: maximumBytes,
                                  requireRemote: false, progress: progress)
    }

    private func receiveDocument(
        messageID: Int64,
        from channel: Int64,
        to destination: URL,
        maximumBytes: Int64?,
        requireRemote: Bool,
        progress: TelegramTransferProgress?
    ) async throws {
        try await waitUntilConnected()
        let message: TDJSONObject
        do {
            message = try await request("getMessage", fields: ["chat_id": channel, "message_id": messageID])
        } catch TelegramError.rejected(code: 400) {
            throw TelegramError.documentUnavailable
        } catch TelegramError.rejected(code: 404) {
            throw TelegramError.documentUnavailable
        }
        guard let remoteFile = Self.documentFile(from: message), let fileID = remoteFile.integer("id") else {
            throw TelegramError.documentUnavailable
        }
        let expectedSize = max(remoteFile.integer("size") ?? 0, remoteFile.integer("expected_size") ?? 0)
        if let maximumBytes {
            guard maximumBytes > 0, maximumBytes < Int64.max, expectedSize <= maximumBytes else {
                throw TelegramError.documentUnavailable
            }
        }
        let observer = UUID()
        activeDownloads[fileID, default: 0] += 1
        if let progress {
            transferObservers[fileID, default: [:]][observer] = { file in
                let total = max(file.integer("size") ?? 0, expectedSize)
                let downloaded = file.object("local")?.integer("downloaded_size") ?? 0
                progress(total > 0 ? min(downloaded, total) : downloaded, total)
            }
        }
        defer {
            removeTransferObserver(observer, fileID: fileID)
            if let active = activeDownloads[fileID], active > 1 {
                activeDownloads[fileID] = active - 1
            } else {
                activeDownloads.removeValue(forKey: fileID)
            }
        }

        if requireRemote {
            guard message.integer("chat_id") == channel, message.integer("id") == messageID,
                  message.object("sending_state") == nil, let remote = remoteFile.object("remote"),
                  remote.bool("is_uploading_completed"), remote.string("id")?.isEmpty == false else {
                throw TelegramError.documentUnavailable
            }
            guard activeDownloads[fileID] == 1 else { throw TelegramError.sessionBusy }
            try await prepareReadback(remoteFile, fileID: fileID)
        }

        let downloaded: TDJSONObject
        do {
            downloaded = try await request("downloadFile", fields: [
                "file_id": fileID,
                "priority": 16,
                "limit": maximumBytes.map { $0 + 1 } ?? 0,
                "synchronous": true
            ], timeout: .seconds(1_800), requiresConnection: true)
        } catch {
            let original = error
            // Let other consumers of the same file finish before cancelling TDLib's
            // shared download for that file. A session typically has one client.
            if activeDownloads[fileID] == 1 {
                await Task {
                    _ = try? await request("cancelDownloadFile", fields: ["file_id": fileID, "only_if_pending": false],
                                           timeout: .seconds(5))
                    // The drive retries a whole chunk. Release abandoned TDLib
                    // byte ranges so failed materializations cannot fill disk.
                    if activeDownloads[fileID] == 1,
                       let file = try? await request("getFile", fields: ["file_id": fileID], timeout: .seconds(5)) {
                        await releaseCache(file, fileID: fileID)
                    }
                }.value
            }
            throw original
        }

        guard downloaded.integer("id") == fileID,
              let local = downloaded.object("local"), local.bool("is_downloading_completed"),
              maximumBytes.map({ (downloaded.integer("size") ?? expectedSize) <= $0 }) ?? true,
              let path = local.string("path"), path.hasPrefix("/") else {
            await releaseCache(downloaded, fileID: fileID)
            throw TelegramError.documentUnavailable
        }
        guard !requireRemote || isCachePath(path) else { throw TelegramError.documentUnavailable }
        let source = URL(fileURLWithPath: path)
        do {
            try await copyDownload(source: source, to: destination, maximumBytes: maximumBytes)
        } catch {
            await releaseCache(downloaded, fileID: fileID)
            throw error
        }
        await releaseCache(downloaded, fileID: fileID)
        let size = downloaded.integer("size") ?? expectedSize
        progress?(size, size)
    }

    private func isCachePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return resolved.path.hasPrefix(filesDirectory.resolvingSymlinksInPath().path + "/")
    }

    private func releaseCache(_ file: TDJSONObject, fileID: Int64) async {
        guard activeDownloads[fileID] == 1, file.integer("id") == fileID,
              let path = file.object("local")?.string("path"), isCachePath(path) else { return }
        _ = try? await request("deleteFile", fields: ["file_id": fileID], timeout: .seconds(5))
    }

    private func prepareReadback(_ file: TDJSONObject, fileID: Int64) async throws {
        guard let local = file.object("local"), let path = local.string("path"),
              !local.bool("is_downloading_active") else { throw TelegramError.documentUnavailable }
        if path.isEmpty {
            guard (local.integer("downloaded_size") ?? 0) == 0, !local.bool("is_downloading_completed") else {
                throw TelegramError.documentUnavailable
            }
            return
        }
        if !isCachePath(path) {
            // TDLib can remember the now-unlinked inputFileLocal. downloadFile will
            // check its existence again. A live source cannot prove remote integrity.
            guard path.hasPrefix("/"), !FileManager.default.fileExists(atPath: path) else {
                throw TelegramError.documentUnavailable
            }
            return
        }
        guard local.bool("can_be_deleted") else { throw TelegramError.documentUnavailable }
        _ = try await request("deleteFile", fields: ["file_id": fileID])
        let cleared = try await request("getFile", fields: ["file_id": fileID])
        guard cleared.integer("id") == fileID, let state = cleared.object("local"),
              state.string("path") == "", state.integer("downloaded_size") == 0,
              !state.bool("is_downloading_active"), !state.bool("is_downloading_completed") else {
            throw TelegramError.documentUnavailable
        }
    }

    private func copyDownload(source: URL, to destination: URL, maximumBytes: Int64?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                          let size = attributes.fileSize, Int64(size) <= (maximumBytes ?? .max) else {
                        throw TelegramError.documentUnavailable
                    }
                    try FileManager.default.copyItem(at: source, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func documentFile(from message: TDJSONObject) -> TDJSONObject? {
        guard let content = message.object("content"), content.type == "messageDocument" else { return nil }
        return content.object("document")?.object("document")
    }

    private static func document(from message: TDJSONObject) -> TelegramDocument? {
        guard let id = message.integer("id"), let content = message.object("content"),
              content.type == "messageDocument", let document = content.object("document") else { return nil }
        let caption = content.object("caption")?.string("text") ?? ""
        let filename = document.string("file_name") ?? ""
        let size = document.object("document")?.integer("size") ?? 0
        let candidate = id > 0 && size > 0 && isConfirmedBlock(message, caption: caption, filename: filename)
        return TelegramDocument(id: id, caption: caption, filename: filename, size: size, isCleanupCandidate: candidate)
    }

    private func removeTransferObserver(_ observer: UUID, fileID: Int64) {
        transferObservers[fileID]?.removeValue(forKey: observer)
        if transferObservers[fileID]?.isEmpty == true {
            transferObservers.removeValue(forKey: fileID)
        }
    }
}
