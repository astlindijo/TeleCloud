import Foundation
import Testing
@testable import TelegramKit

struct TelegramKitTests {
    @Test func phoneCodeAndTwoFactorCanCompleteAfterAnInvalidCode() async throws {
        let fixture = AuthFixture(mode: .newLogin)
        let session = await makeSession(fixture)
        try await expectState(.phoneNumber, from: session)
        try await session.submitPhone("+10000000000")
        try await expectState(.code, from: session)
        await #expect(throws: TelegramError.invalidCode) {
            try await session.submitCode("wrong")
        }
        #expect(await session.authorizationState() == .code)
        try await session.submitCode("fixture-code")
        try await expectState(.password, from: session)
        try await session.submitPassword("fixture-password")
        try await session.waitUntilReady()
        #expect(await session.authorizationState() == .ready)
        await session.close()
        #expect(await session.authorizationState() == .closed)
    }

    @Test func savedSessionSuppliesEncryptedDatabaseKeyAndEmitsInitialState() async throws {
        let fixture = AuthFixture(mode: .restored)
        let session = await makeSession(fixture)
        try await session.waitUntilReady()
        let data = try #require(fixture.firstRequest())
        let parameters = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(parameters["@type"] as? String == "setTdlibParameters")
        #expect(parameters["database_encryption_key"] as? String == fixtureDatabaseKey.base64EncodedString())
        #expect(parameters["database_directory"] as? String != parameters["files_directory"] as? String)
        var updates = await session.authorizationStates().makeAsyncIterator()
        #expect(await updates.next() == .ready)
        try await session.waitUntilConnected()
        try await session.logout()
        #expect(await updates.next() == .closed)
        #expect(await updates.next() == nil)
    }

    @Test func failedParametersDoNotExposeTDLibErrorText() async throws {
        let fixture = AuthFixture(mode: .rejected)
        let session = await makeSession(fixture)
        await #expect(throws: TelegramError.authorizationFailed("Telegram rejected the request (code 406).")) {
            try await session.waitUntilReady()
        }
        #expect(await session.authorizationState() == .failed("Telegram rejected the request (code 406)."))
        await session.close()
    }

    @Test func serverResponseDeterminesReadinessEvenBeforeConnectionStateReady() async throws {
        let fixture = AuthFixture(mode: .updating)
        let session = await makeSession(fixture)
        try await session.waitUntilConnected()
        #expect(fixture.requestTypes().contains("pingProxy"))
        await session.close()
    }

    @Test func cachedReadyStateCannotMaskAnUnreachableServer() async throws {
        let fixture = AuthFixture(mode: .offline)
        let session = await makeSession(fixture)
        await #expect(throws: TelegramError.rejected(code: 500)) {
            try await session.waitUntilConnected()
        }
        await session.close()
    }

    @Test func aNetworkFailureAndNormalCloseDoNotLogOut() async throws {
        let fixture = AuthFixture(mode: .offline)
        let session = await makeSession(fixture)
        try await session.waitUntilReady()
        await #expect(throws: TelegramError.rejected(code: 500)) {
            try await session.waitUntilConnected()
        }
        #expect(await session.authorizationState() == .ready)
        await session.close()
        #expect(await session.authorizationState() == .closed)
        #expect(!fixture.requestTypes().contains("logOut"))
    }

    @Test func cleanupRevokesOnlyTheSelectedConfirmedBlockMessages() async throws {
        let fixture = AuthFixture(mode: .restored)
        let session = await makeSession(fixture)
        try await session.deleteDocuments(channel: -1000000000123, messages: [1048576, 2097152])
        let request = try #require(fixture.lastRequest(ofType: "deleteMessages"))
        #expect(request.integer("chat_id") == -1000000000123)
        #expect(request.fields["message_ids"] as? [Int64] == [1048576, 2097152])
        #expect(request.bool("revoke"))
        await session.close()
    }

    @Test(arguments: ["journal", "invalidUUID", "negativeIndex", "wrongFilename", "pending",
                      "wrongChat", "identityMismatch", "missing", "forwarded", "pinned", "anotherSender",
                      "scheduled", "noPermission"])
    func cleanupRejectsTheEntireBatchIfOneMessageIsUnsafe(_ invalid: String) async throws {
        let fixture = AuthFixture(mode: .unsafeBlock(invalid))
        let session = await makeSession(fixture)
        await #expect(throws: TelegramError.documentUnavailable) {
            try await session.deleteDocuments(channel: -1000000000123, messages: [1048576, 2097152])
        }
        #expect(!fixture.requestTypes().contains("deleteMessages"))
        await session.close()
    }

    @Test func uploadUsesPinnedTDLibSchemaAndReturnsConfirmedMessageID() async throws {
        let fixture = AuthFixture(mode: .restored)
        let session = await makeSession(fixture)
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data([0x01]).write(to: path, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: path) }
        try await session.waitUntilReady()
        let id = try await session.upload(channel: -1000000000123, file: path, tag: "telecloud-v1:block")
        #expect(id == 1_048_576)
        await session.close()
    }

    @Test func retryWaitsForAnExistingTaggedSendInsteadOfUploadingAgain() async throws {
        let fixture = AuthFixture(mode: .resumeUpload)
        let session = await makeSession(fixture)
        let existing = try await session.find(channel: -1000000000123, tag: "telecloud-v1:block")
        #expect(existing == 1_048_576)
        #expect(!fixture.requestTypes().contains("sendMessage"))
        await session.close()
    }

    @Test func oversizedDocumentIsRejectedBeforeDownloading() async throws {
        let fixture = AuthFixture(mode: .restored)
        let session = await makeSession(fixture)
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        await #expect(throws: TelegramError.documentUnavailable) {
            try await session.download(channel: -1000000000123, message: 123, to: path, maximumBytes: 32)
        }
        #expect(fixture.requestTypes().contains("getMessage"))
        #expect(!fixture.requestTypes().contains("downloadFile"))
        #expect(!FileManager.default.fileExists(atPath: path.path))
        await session.close()
    }

    @Test func verificationDropsTheCachedFileBeforeRequestingTheRemoteCopy() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let cache = directory.appending(path: "files")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cached = cache.appending(path: "cached")
        let fresh = cache.appending(path: "fresh")
        let destination = directory.appending(path: "readback")
        try Data("old".utf8).write(to: cached)
        try Data("new".utf8).write(to: fresh)
        let fixture = AuthFixture(mode: .readback(local: cached, returned: fresh))
        let session = await makeSession(fixture, directory: directory)
        try await session.downloadVerifiedCopy(channel: -1000000000123, message: 123, to: destination, maximumBytes: 3)
        #expect(try Data(contentsOf: destination) == Data("new".utf8))
        #expect(fixture.requestTypes().suffix(5) == ["getMessage", "deleteFile", "getFile", "downloadFile", "deleteFile"])
        await session.close()
    }

    @Test func verificationRejectsAReusedUploadSourceAndPreservesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "original")
        let destination = directory.appending(path: "readback")
        try Data("old".utf8).write(to: source)
        let fixture = AuthFixture(mode: .readback(local: directory.appending(path: "missing"), returned: source))
        let session = await makeSession(fixture, directory: directory)
        await #expect(throws: TelegramError.documentUnavailable) {
            try await session.downloadVerifiedCopy(channel: -1000000000123, message: 123, to: destination, maximumBytes: 3)
        }
        #expect(fixture.requestTypes().contains("downloadFile"))
        #expect(!fixture.requestTypes().contains("deleteFile"))
        #expect(try Data(contentsOf: source) == Data("old".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        await session.close()
    }

    @Test func verificationCannotPurgeAStillPresentLocalUpload() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appending(path: "original")
        let destination = directory.appending(path: "readback")
        try Data("old".utf8).write(to: original)
        let fixture = AuthFixture(mode: .readback(local: original, returned: original))
        let session = await makeSession(fixture, directory: directory)
        await #expect(throws: TelegramError.documentUnavailable) {
            try await session.downloadVerifiedCopy(channel: -1000000000123, message: 123, to: destination, maximumBytes: 3)
        }
        #expect(!fixture.requestTypes().contains("downloadFile"))
        #expect(!fixture.requestTypes().contains("deleteFile"))
        #expect(try Data(contentsOf: original) == Data("old".utf8))
        await session.close()
    }

    private func makeSession(_ fixture: AuthFixture, directory: URL = FileManager.default.temporaryDirectory.appending(path: "telecloud-test")) async -> TelegramSession {
        let session = TelegramSession(transport: fixture, clientID: 1,
                                      directory: directory,
                                      credentials: TelegramCredentials(apiID: 123, apiHash: "fixture-hash",
                                                                       databaseKey: fixtureDatabaseKey))
        await session.startReceiving(fixture.updates)
        fixture.emitAuthorization("authorizationStateWaitTdlibParameters")
        return session
    }

    private func expectState(_ state: TelegramAuthorizationState, from session: TelegramSession) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await session.authorizationState() != state, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await session.authorizationState() == state)
    }
}

private let fixtureDatabaseKey = Data(repeating: 0xA5, count: 32)

/// Exercises the session's actual JSON request/response handling without a Telegram account.
private final class AuthFixture: TDJSONTransport, @unchecked Sendable {
    enum Mode {
        case newLogin, restored, rejected, resumeUpload, updating, offline
        case readback(local: URL, returned: URL)
        case unsafeBlock(String)
    }

    let updates: AsyncStream<TDJSONObject>
    private let continuation: AsyncStream<TDJSONObject>.Continuation
    private let mode: Mode
    private let lock = NSLock()
    private var requests: [Data] = []

    init(mode: Mode) {
        self.mode = mode
        (updates, continuation) = AsyncStream<TDJSONObject>.makeStream()
    }

    func firstRequest() -> Data? {
        lock.withLock { requests.first }
    }

    func lastRequest(ofType type: String) -> TDJSONObject? {
        lock.withLock {
            requests.reversed().compactMap { data in
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).map(TDJSONObject.init)
            }.first { $0.type == type }
        }
    }

    func requestTypes() -> [String] {
        lock.withLock {
            requests.compactMap { data in
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["@type"] as? String
            }
        }
    }

    func send(_ payload: Data, to clientID: Int32) {
        lock.withLock { requests.append(payload) }
        guard let input = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let extra = input["@extra"] as? String else { return }
        var reply: [String: Any] = ["@type": "ok", "@extra": extra]
        switch input["@type"] as? String {
        case "setTdlibParameters":
            switch mode {
            case .newLogin:
                emitAuthorization("authorizationStateWaitPhoneNumber")
            case .updating:
                emitAuthorization("authorizationStateReady")
                emit(["@type": "updateConnectionState", "state": ["@type": "connectionStateUpdating"]])
            case .restored, .resumeUpload, .readback, .offline, .unsafeBlock:
                emitAuthorization("authorizationStateReady")
                emit(["@type": "updateConnectionState", "state": ["@type": "connectionStateReady"]])
            case .rejected:
                reply = ["@type": "error", "@extra": extra, "code": 406, "message": "fixture secret"]
            }
        case "setAuthenticationPhoneNumber":
            emitAuthorization("authorizationStateWaitCode")
        case "checkAuthenticationCode":
            if input["code"] as? String == "fixture-code" {
                emitAuthorization("authorizationStateWaitPassword")
            } else {
                reply = ["@type": "error", "@extra": extra, "code": 400, "message": "PHONE_CODE_INVALID"]
            }
        case "checkAuthenticationPassword":
            emitAuthorization("authorizationStateReady")
        case "logOut":
            emit(reply)
            close(clientID)
            return
        case "pingProxy":
            if case .offline = mode {
                reply = ["@type": "error", "@extra": extra, "code": 500]
            } else {
                reply = ["@type": "seconds", "@extra": extra, "seconds": 0.123]
            }
        case "getChat":
            reply = ["@type": "chat", "@extra": extra, "id": Int64(-1000000000123), "title": "Drive",
                     "message_auto_delete_time": 0,
                     "type": ["@type": "chatTypeSupergroup", "supergroup_id": 123, "is_channel": true] as [String: Any]]
        case "getSupergroup":
            reply = ["@type": "supergroup", "@extra": extra, "id": 123,
                     "status": ["@type": "chatMemberStatusCreator", "is_member": true] as [String: Any]]
        case "getMessages":
            let ids = input["message_ids"] as? [Int64] ?? []
            reply = ["@type": "messages", "@extra": extra, "messages": ids.map(blockMessage)]
        case "getMessageProperties":
            var allowed = true
            if case .unsafeBlock("noPermission") = mode, input["message_id"] as? Int64 == 2097152 { allowed = false }
            reply = ["@type": "messageProperties", "@extra": extra, "can_be_deleted_for_all_users": allowed]
        case "deleteMessages": break
        case "getChatHistory":
            let channel = input["chat_id"] as? Int64 ?? 0
            emitSendSuccess(channel: channel)
            let message: [String: Any] = [
                "@type": "message",
                "id": Int64(9),
                "chat_id": channel,
                "sending_state": ["@type": "messageSendingStatePending"],
                "content": [
                    "@type": "messageDocument",
                    "document": ["file_name": "example.bin"],
                    "caption": ["text": "telecloud-v1:block"]
                ] as [String: Any]
            ]
            reply = ["@type": "messages", "@extra": extra, "messages": [message]]
        case "getMessage":
            var file: [String: Any] = ["id": 10, "size": 64]
            if case let .readback(local, _) = mode {
                file["size"] = 3
                file["local"] = ["path": local.path, "can_be_deleted": true, "is_downloading_completed": true] as [String: Any]
                file["remote"] = ["id": "remote-document", "is_uploading_completed": true] as [String: Any]
            }
            reply = [
                "@type": "message", "@extra": extra, "chat_id": Int64(-1000000000123), "id": 123,
                "content": ["@type": "messageDocument", "document": ["document": file]] as [String: Any]
            ]
        case "deleteFile": break
        case "getFile":
            reply = ["@type": "file", "@extra": extra, "id": 10, "local": ["path": "", "downloaded_size": 0] as [String: Any]]
        case "downloadFile":
            if case let .readback(_, returned) = mode {
                reply = ["@type": "file", "@extra": extra, "id": 10, "size": 3,
                         "local": ["path": returned.path, "is_downloading_completed": true] as [String: Any]]
            }
        case "sendMessage":
            let content = input["input_message_content"] as? [String: Any]
            let document = content?["document"] as? [String: Any]
            let file = document?["document"] as? [String: Any]
            guard document?["@type"] as? String == "inputDocument", file?["@type"] as? String == "inputFileLocal" else {
                emit(["@type": "error", "@extra": extra, "code": 400, "message": "Unsupported document schema"])
                return
            }
            let channel = input["chat_id"] as? Int64 ?? 0
            emitSendSuccess(channel: channel)
            reply = [
                "@type": "message",
                "@extra": extra,
                "id": Int64(9),
                "chat_id": channel,
                "sending_state": ["@type": "messageSendingStatePending"]
            ]
        default:
            reply = ["@type": "error", "@extra": extra, "code": 400, "message": "Unexpected fixture request"]
        }
        emit(reply)
    }

    func close(_ clientID: Int32) {
        emitAuthorization("authorizationStateClosed")
        continuation.finish()
    }

    func emitAuthorization(_ state: String) {
        emit(["@type": "updateAuthorizationState", "authorization_state": ["@type": state]])
    }

    private func emit(_ fields: [String: Any]) {
        continuation.yield(TDJSONObject(fields: fields))
    }

    private func blockMessage(_ id: Int64) -> Any {
        let operation = "550E8400-E29B-41D4-A716-446655440000"
        var caption = "telecloud-v1:block:\(operation):0"
        var name = "telecloud-block-0.bin"
        var message: [String: Any] = ["@type": "message", "chat_id": Int64(-1000000000123), "id": id,
                                      "is_channel_post": true, "is_outgoing": true]
        if case let .unsafeBlock(kind) = mode, id == 2097152 {
            switch kind {
            case "journal": caption = "telecloud-v1:journal:\(operation)"
            case "invalidUUID": caption = "telecloud-v1:block:invalid:0"
            case "negativeIndex":
                caption = "telecloud-v1:block:\(operation):-1"
                name = "telecloud-block--1.bin"
            case "wrongFilename": name = "original.bin"
            case "pending": message["sending_state"] = ["@type": "messageSendingStatePending"]
            case "wrongChat": message["chat_id"] = Int64(-1000000000999)
            case "identityMismatch": message["id"] = Int64(3145728)
            case "missing": return NSNull()
            case "forwarded": message["forward_info"] = ["@type": "messageForwardInfo"]
            case "pinned": message["is_pinned"] = true
            case "anotherSender": message["is_outgoing"] = false
            case "scheduled": message["scheduling_state"] = ["@type": "messageSchedulingStateSendWhenOnline"]
            default: break
            }
        }
        message["content"] = [
            "@type": "messageDocument", "caption": ["text": caption],
            "document": ["file_name": name, "document": ["size": 32]] as [String: Any]
        ] as [String: Any]
        return message
    }

    private func emitSendSuccess(channel: Int64) {
        emit([
            "@type": "updateMessageSendSucceeded",
            "old_message_id": Int64(9),
            "message": ["id": Int64(1_048_576), "chat_id": channel]
        ])
    }
}
