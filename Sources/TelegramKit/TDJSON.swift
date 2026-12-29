import Darwin
import Foundation

/// The only non-Sendable representation is a Foundation JSON dictionary. TDLib responses
/// are copied off the native receive buffer and their immutable values are never mutated.
struct TDJSONObject: @unchecked Sendable {
    let fields: [String: Any]

    var type: String? { string("@type") }

    func string(_ key: String) -> String? { fields[key] as? String }
    func bool(_ key: String) -> Bool { fields[key] as? Bool ?? false }

    func integer(_ key: String) -> Int64? {
        if let number = fields[key] as? NSNumber { return number.int64Value }
        if let string = fields[key] as? String { return Int64(string) }
        return nil
    }

    func object(_ key: String) -> TDJSONObject? {
        (fields[key] as? [String: Any]).map(TDJSONObject.init)
    }

    func objects(_ key: String) -> [TDJSONObject] {
        (fields[key] as? [[String: Any]] ?? []).map(TDJSONObject.init)
    }

    var error: TelegramError {
        let code = Int(integer("code") ?? 500)
        // TDLib reserves 406 for messages applications must never handle or surface.
        guard code != 406 else { return .rejected(code: code) }
        let message = string("message") ?? ""
        if code == 429 || message.hasPrefix("FLOOD_WAIT_") {
            let digits = message.reversed().prefix(while: { $0.isASCII && $0.isNumber })
            let seconds = Int(String(digits.reversed())) ?? 60
            return .rateLimited(seconds: max(seconds, 1))
        }
        switch message {
        case "API_ID_INVALID", "API_HASH_INVALID": return .invalidCredentials
        case "PHONE_NUMBER_INVALID": return .invalidPhoneNumber
        case "PHONE_CODE_INVALID", "PHONE_CODE_EMPTY": return .invalidCode
        case "PHONE_CODE_EXPIRED": return .expiredCode
        case "PASSWORD_HASH_INVALID": return .invalidPassword
        default: return .rejected(code: code)
        }
    }
}

/// Both the app and the extension can access an authorized session, but only one
/// TDLib instance can open its database at a time. Keep the lock for the lifetime
/// of the native client, including all asynchronous shutdown work.
final class TDSessionLease: @unchecked Sendable {
    private let descriptor: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appending(path: "session.lock").path(percentEncoded: false)
        let descriptor = path.withCString { open($0, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, 0o600) }
        guard descriptor >= 0 else { throw TelegramError.sessionStorageUnavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let reason = errno
            Darwin.close(descriptor)
            throw reason == EWOULDBLOCK ? TelegramError.sessionBusy : TelegramError.sessionStorageUnavailable
        }
        self.descriptor = descriptor
    }

    deinit { Darwin.close(descriptor) }
}

protocol TDJSONTransport: Sendable {
    func send(_ payload: Data, to clientID: Int32)
    func close(_ clientID: Int32)
}

/// TDLib permits concurrent sends but requires one serialized receive loop per
/// process. No code outside this transport calls into that receive entry point.
final class TDJSONRuntime: TDJSONTransport, @unchecked Sendable {
    private typealias CreateClient = @convention(c) () -> Int32
    private typealias Send = @convention(c) (Int32, UnsafePointer<CChar>) -> Void
    private typealias Receive = @convention(c) (Double) -> UnsafePointer<CChar>?
    private typealias Execute = @convention(c) (UnsafePointer<CChar>) -> UnsafePointer<CChar>?

    private struct Subscription {
        let updates: AsyncStream<TDJSONObject>.Continuation
        let lease: TDSessionLease
    }

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var value: TDJSONRuntime?
    }

    private static let registry = Registry()
    private let libraryURL: URL
    private let createClient: CreateClient
    private let sendJSON: Send
    private let receiveJSON: Receive
    private let lock = NSLock()
    private let receiver = DispatchQueue(label: "TeleCloud.TDLib.Receive", qos: .utility)
    private var clients: [Int32: Subscription] = [:]
    private var receiving = false

    static func load(from url: URL) throws -> TDJSONRuntime {
        try registry.lock.withLock {
            let canonicalURL = url.resolvingSymlinksInPath()
            if let runtime = registry.value {
                guard runtime.libraryURL == canonicalURL else { throw TelegramError.libraryUnavailable }
                return runtime
            }
            let runtime = try TDJSONRuntime(libraryURL: canonicalURL)
            registry.value = runtime
            return runtime
        }
    }

    private init(libraryURL: URL) throws {
        guard libraryURL.isFileURL, let handle = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw TelegramError.libraryUnavailable
        }
        guard let createClientSymbol = dlsym(handle, "td_create_client_id"),
              let sendSymbol = dlsym(handle, "td_send"),
              let receiveSymbol = dlsym(handle, "td_receive"),
              let executeSymbol = dlsym(handle, "td_execute") else {
            dlclose(handle)
            throw TelegramError.libraryUnavailable
        }
        self.libraryURL = libraryURL
        createClient = unsafeBitCast(createClientSymbol, to: CreateClient.self)
        sendJSON = unsafeBitCast(sendSymbol, to: Send.self)
        receiveJSON = unsafeBitCast(receiveSymbol, to: Receive.self)
        let execute = unsafeBitCast(executeSymbol, to: Execute.self)
        _ = #"{"@type":"setLogVerbosityLevel","new_verbosity_level":0}"#.withCString(execute)
        _ = #"{"@type":"setLogStream","log_stream":{"@type":"logStreamEmpty"}}"#.withCString(execute)
        // Keep the image open for the process lifetime. TDLib uses native workers
        // and process-global singleton state even after the last client closes.
    }

    func connect(lease: TDSessionLease) -> (Int32, AsyncStream<TDJSONObject>) {
        let clientID = createClient()
        let (updates, continuation) = AsyncStream<TDJSONObject>.makeStream()
        lock.withLock {
            clients[clientID] = Subscription(updates: continuation, lease: lease)
            if !receiving {
                receiving = true
                receiver.async { self.receiveUpdates() }
            }
        }
        #"{"@type":"getAuthorizationState"}"#.withCString { sendJSON(clientID, $0) }
        return (clientID, updates)
    }

    func send(_ payload: Data, to clientID: Int32) {
        String(decoding: payload, as: UTF8.self).withCString { sendJSON(clientID, $0) }
    }

    func close(_ clientID: Int32) {
        lock.withLock {
            guard clients[clientID] != nil else { return }
            #"{"@type":"close"}"#.withCString { sendJSON(clientID, $0) }
        }
    }

    private func receiveUpdates() {
        while lock.withLock({
            receiving = !clients.isEmpty
            return receiving
        }) {
            guard let pointer = receiveJSON(1) else { continue }
            let data = Data(bytes: pointer, count: strlen(pointer))
            guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let update = TDJSONObject(fields: fields)
            guard let clientID = update.integer("@client_id").flatMap(Int32.init(exactly:)) else { continue }
            switch update.type {
            case "updateAuthorizationState":
                if update.object("authorization_state")?.type == "authorizationStateClosed" {
                    // Remove the subscription and release the interprocess lease
                    // before the actor observes closure.
                    let continuation = lock.withLock { clients.removeValue(forKey: clientID)?.updates }
                    continuation?.yield(update)
                    continuation?.finish()
                    continue
                }
            case "updateFile", "updateMessageSendSucceeded", "updateMessageSendFailed", "updateDeleteMessages":
                break
            default:
                guard update.string("@extra") != nil else { continue }
            }
            lock.withLock { clients[clientID]?.updates }?.yield(update)
        }
    }
}
