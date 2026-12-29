import Foundation

public actor TelegramSession {
    private struct PendingRequest {
        let continuation: CheckedContinuation<TDJSONObject, any Error>
        let deadline: Task<Void, Never>
        let requiresConnection: Bool
    }

    struct PendingMessage: Hashable {
        let channel: Int64
        let id: Int64
    }

    private struct SendConfirmation {
        let continuation: CheckedContinuation<Int64, any Error>
        let deadline: Task<Void, Never>
    }

    private let transport: any TDJSONTransport
    private let clientID: Int32
    let directory: URL
    let filesDirectory: URL
    private let credentials: TelegramCredentials
    private var receiveTask: Task<Void, Never>?
    private var requests: [UUID: PendingRequest] = [:]
    private var observers: [UUID: AsyncStream<TelegramAuthorizationState>.Continuation] = [:]
    private var state: TelegramAuthorizationState = .initializing
    private var lastNetworkActivity: ContinuousClock.Instant?
    private var transferMonitor: Task<Void, Never>?
    private var parametersRequested = false
    private var closing = false
    private var waitUntil: ContinuousClock.Instant?
    private var confirmations: [PendingMessage: SendConfirmation] = [:]
    var sendsAwaitingConfirmation = 0
    var sendResults: [PendingMessage: Result<Int64, TelegramError>] = [:]
    var transferObservers: [Int64: [UUID: @Sendable (TDJSONObject) -> Void]] = [:]
    var activeDownloads: [Int64: Int] = [:]

    public init(libraryURL: URL, directory: URL, credentials: TelegramCredentials) async throws {
        guard credentials.apiID > 0, !credentials.apiHash.isEmpty else { throw TelegramError.invalidCredentials }
        guard credentials.databaseKey.count == 32 else { throw TelegramError.sessionStorageUnavailable }
        let runtime = try TDJSONRuntime.load(from: libraryURL)
        let lease = try TDSessionLease(directory: directory)
        let filesDirectory = directory.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: filesDirectory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let (clientID, updates) = runtime.connect(lease: lease)
        self.init(transport: runtime, clientID: clientID, directory: directory, credentials: credentials)
        startReceiving(updates)
    }

    init(transport: any TDJSONTransport, clientID: Int32, directory: URL, credentials: TelegramCredentials) {
        self.transport = transport
        self.clientID = clientID
        self.directory = directory
        self.filesDirectory = directory.appending(path: "files", directoryHint: .isDirectory)
        self.credentials = credentials
    }

    func startReceiving(_ updates: AsyncStream<TDJSONObject>) {
        receiveTask = Task { [weak self] in
            for await update in updates {
                guard let self else { break }
                await self.consume(update)
            }
        }
    }

    deinit {
        receiveTask?.cancel()
        transferMonitor?.cancel()
        transport.close(clientID)
    }

    public func authorizationState() -> TelegramAuthorizationState { state }

    public func authorizationStates() -> AsyncStream<TelegramAuthorizationState> {
        let (stream, continuation) = AsyncStream<TelegramAuthorizationState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(state)
        if state == .closed {
            continuation.finish()
            return stream
        }
        let id = UUID()
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    public func waitUntilReady() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        while true {
            switch state {
            case .ready: return
            case .initializing: break
            case .closed: throw TelegramError.sessionClosed
            case .phoneNumber, .code, .password: throw TelegramError.authorizationRequired
            case .unsupported: throw TelegramError.unsupportedAuthorization
            case .failed(let explanation): throw TelegramError.authorizationFailed(explanation)
            }
            if clock.now >= deadline { throw TelegramError.timedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// TDLib documents updateConnectionState as display-only. A session can be
    /// authorized offline or already transferring while it reports "updating".
    public func waitUntilConnected() async throws {
        try await waitUntilReady()
        guard !closing else { throw TelegramError.sessionClosed }
        if let lastNetworkActivity, lastNetworkActivity.duration(to: .now) < .seconds(30) { return }
        // Without a proxy argument TDLib probes a Telegram server directly.
        let result = try await request("pingProxy", timeout: .seconds(15))
        guard result.type == "seconds" else { throw TelegramError.unexpectedResponse }
        lastNetworkActivity = .now
    }

    public func submitPhone(_ phoneNumber: String) async throws {
        guard state == .phoneNumber else { throw TelegramError.authorizationRequired }
        _ = try await request("setAuthenticationPhoneNumber", fields: ["phone_number": phoneNumber])
    }

    public func submitCode(_ code: String) async throws {
        guard state == .code else { throw TelegramError.authorizationRequired }
        _ = try await request("checkAuthenticationCode", fields: ["code": code])
    }

    public func submitPassword(_ password: String) async throws {
        guard state == .password else { throw TelegramError.authorizationRequired }
        _ = try await request("checkAuthenticationPassword", fields: ["password": password])
    }

    public func logout() async throws {
        try await waitUntilReady()
        _ = try await request("logOut")
        guard await waitForClosure() else { throw TelegramError.timedOut }
    }

    public func close() async {
        if state != .closed, !closing {
            closing = true
            transport.close(clientID)
        }
        _ = await waitForClosure()
    }

    private func waitForClosure() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        while state != .closed {
            guard ContinuousClock.now < deadline else { return false }
            // A caller can be cancelled while unwinding a Finder transfer.
            // The native runtime retains the lease until it receives Closed.
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        return true
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func setState(_ state: TelegramAuthorizationState) {
        guard self.state != state else { return }
        self.state = state
        for observer in observers.values { observer.yield(state) }
        if state == .closed {
            transferMonitor?.cancel()
            transferMonitor = nil
            for observer in observers.values { observer.finish() }
            observers.removeAll()
            for id in Array(requests.keys) { settle(id, result: .failure(TelegramError.sessionClosed)) }
            for message in Array(confirmations.keys) {
                settleConfirmation(message, result: .failure(TelegramError.sessionClosed))
            }
        }
    }

    private func consume(_ update: TDJSONObject) {
        if let extra = update.string("@extra"), let id = UUID(uuidString: extra) {
            if update.type == "error" {
                let error = update.error
                enforceRateLimit(for: error)
                settle(id, result: .failure(error))
            } else {
                settle(id, result: .success(update))
            }
            return
        }
        switch update.type {
        case "updateAuthorizationState":
            consumeAuthorization(update.object("authorization_state")?.type)
        case "updateMessageSendSucceeded", "updateMessageSendFailed":
            if update.type == "updateMessageSendSucceeded" { lastNetworkActivity = .now }
            recordSendResult(update)
        case "updateDeleteMessages":
            guard sendsAwaitingConfirmation > 0, update.bool("is_permanent"),
                  let channel = update.integer("chat_id"),
                  let deletedIDs = update.fields["message_ids"] as? [Int64] else { return }
            for id in deletedIDs {
                storeConfirmation(PendingMessage(channel: channel, id: id), result: .failure(.documentUnavailable))
            }
        case "updateFile":
            guard let file = update.object("file"), let fileID = file.integer("id") else { return }
            if file.object("local")?.bool("is_downloading_active") == true ||
               file.object("remote")?.bool("is_uploading_active") == true {
                lastNetworkActivity = .now
            }
            guard let callbacks = transferObservers[fileID] else { return }
            for callback in callbacks.values { callback(file) }
        default:
            break
        }
    }

    private func consumeAuthorization(_ type: String?) {
        switch type {
        case "authorizationStateWaitTdlibParameters":
            guard !parametersRequested, !closing else { return }
            parametersRequested = true
            Task { await provideParameters() }
        case "authorizationStateWaitPhoneNumber": setState(.phoneNumber)
        case "authorizationStateWaitCode": setState(.code)
        case "authorizationStateWaitPassword": setState(.password)
        case "authorizationStateReady": setState(.ready)
        case "authorizationStateClosed": setState(.closed)
        case "authorizationStateLoggingOut", "authorizationStateClosing":
            closing = true
            setState(.initializing)
        case "authorizationStateWaitEmailAddress", "authorizationStateWaitEmailCode":
            setState(.unsupported("Telegram requires email verification for this sign-in."))
        case "authorizationStateWaitPremiumPurchase":
            setState(.unsupported("Telegram requires a Premium purchase for this sign-in."))
        case "authorizationStateWaitRegistration":
            setState(.unsupported("Create a Telegram account in the official app first."))
        case "authorizationStateWaitOtherDeviceConfirmation":
            setState(.unsupported("Telegram is waiting for confirmation from another device."))
        default:
            setState(.unsupported("Telegram requested a sign-in method that TeleCloud does not support."))
        }
    }

    private func provideParameters() async {
        let language = Locale.current.language.minimalIdentifier
        do {
            _ = try await request("setTdlibParameters", fields: [
                "database_directory": directory.appending(path: "database", directoryHint: .isDirectory).path,
                "files_directory": filesDirectory.path,
                "database_encryption_key": credentials.databaseKey.base64EncodedString(),
                "use_file_database": true,
                "use_chat_info_database": true,
                "use_message_database": true,
                "use_secret_chats": false,
                "api_id": credentials.apiID,
                "api_hash": credentials.apiHash,
                "system_language_code": language.isEmpty ? "en" : language,
                "device_model": "Mac",
                "application_version": "1.0"
            ])
        } catch {
            guard !closing, state == .initializing else { return }
            let explanation = (error as? TelegramError)?.errorDescription ?? "Telegram could not open its local session."
            setState(.failed(explanation))
        }
    }

    func request(_ type: String, fields: [String: Any] = [:], timeout: Duration = .seconds(30),
                 requiresConnection: Bool = false) async throws -> TDJSONObject {
        guard !closing else { throw TelegramError.sessionClosed }
        if let waitUntil, ContinuousClock.now < waitUntil {
            let remaining = ContinuousClock.now.duration(to: waitUntil).components
            throw TelegramError.rateLimited(seconds: max(1, Int(remaining.seconds + 1)))
        }

        let id = UUID()
        var fields = fields
        fields["@type"] = type
        fields["@extra"] = id.uuidString
        let payload = try JSONSerialization.data(withJSONObject: fields)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) }
                    catch { return }
                    await self?.settle(id, result: .failure(TelegramError.timedOut))
                }
                requests[id] = PendingRequest(continuation: continuation, deadline: deadline, requiresConnection: requiresConnection)
                transport.send(payload, to: clientID)
                if requiresConnection { monitorTransfers() }
            }
        } onCancel: {
            Task { await self.settle(id, result: .failure(CancellationError())) }
        }
    }

    private func settle(_ id: UUID, result: Result<TDJSONObject, any Error>) {
        guard let pending = requests.removeValue(forKey: id) else { return }
        pending.deadline.cancel()
        pending.continuation.resume(with: result)
    }

    func enforceRateLimit(for error: TelegramError) {
        guard case .rateLimited(let delay) = error else { return }
        let deadline = ContinuousClock.now + .seconds(delay)
        if let waitUntil, waitUntil > deadline { return }
        waitUntil = deadline
    }

    private func recordSendResult(_ update: TDJSONObject) {
        guard sendsAwaitingConfirmation > 0,
              let message = update.object("message"),
              let channel = message.integer("chat_id"),
              let oldID = update.integer("old_message_id") else { return }
        let pending = PendingMessage(channel: channel, id: oldID)
        if let error = update.object("error") {
            let failure = error.error
            enforceRateLimit(for: failure)
            storeConfirmation(pending, result: .failure(failure))
        } else if let confirmedID = message.integer("id") {
            storeConfirmation(pending, result: .success(confirmedID))
        }
    }

    func waitForSend(_ message: PendingMessage) async throws -> Int64 {
        if let result = sendResults.removeValue(forKey: message) { return try result.get() }
        guard !closing else { throw TelegramError.sessionClosed }
        guard confirmations[message] == nil else { throw TelegramError.sessionBusy }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(1_800)) }
                    catch { return }
                    await self?.settleConfirmation(message, result: .failure(TelegramError.timedOut))
                }
                confirmations[message] = SendConfirmation(continuation: continuation, deadline: deadline)
                monitorTransfers()
            }
        } onCancel: {
            Task { await self.settleConfirmation(message, result: .failure(CancellationError())) }
        }
    }

    private func storeConfirmation(_ message: PendingMessage, result: Result<Int64, TelegramError>) {
        if confirmations[message] != nil {
            settleConfirmation(message, result: result.mapError { $0 as any Error })
        } else {
            // An update can arrive before the sendMessage request's caller
            // resumes and learns the temporary ID.
            if sendResults.count == 256 { sendResults.removeAll(keepingCapacity: true) }
            sendResults[message] = result
        }
    }

    private func settleConfirmation(_ message: PendingMessage, result: Result<Int64, any Error>) {
        guard let confirmation = confirmations.removeValue(forKey: message) else { return }
        confirmation.deadline.cancel()
        confirmation.continuation.resume(with: result)
    }

    private var hasTransfers: Bool {
        !confirmations.isEmpty || requests.values.contains(where: \.requiresConnection)
    }

    private func monitorTransfers() {
        guard transferMonitor == nil, hasTransfers else { return }
        transferMonitor = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            await self?.checkTransfers()
        }
    }

    private func checkTransfers() async {
        defer {
            transferMonitor = nil
            if !closing { monitorTransfers() }
        }
        guard !closing, hasTransfers else { return }
        let previousActivity = lastNetworkActivity
        do {
            try await waitUntilConnected()
        } catch {
            // A transfer may have resumed while the probe was in flight.
            guard previousActivity == lastNetworkActivity else { return }
            for (id, request) in requests where request.requiresConnection {
                settle(id, result: .failure(error))
            }
            for message in Array(confirmations.keys) {
                settleConfirmation(message, result: .failure(error))
            }
        }
    }
}
