import Foundation

public struct TelegramCredentials: Sendable {
    public let apiID: Int32
    public let apiHash: String
    public let databaseKey: Data

    public init(apiID: Int32, apiHash: String, databaseKey: Data) {
        self.apiID = apiID
        self.apiHash = apiHash
        self.databaseKey = databaseKey
    }
}

public enum TelegramAuthorizationState: Equatable, Sendable {
    case initializing
    case phoneNumber
    case code
    case password
    case ready
    case closed
    case unsupported(String)
    case failed(String)
}

public struct TelegramChannel: Identifiable, Sendable {
    public let id: Int64
    public let title: String
}

public struct TelegramDocument: Identifiable, Sendable {
    public let id: Int64
    public let caption: String
    public let filename: String
    public let size: Int64
    /// Identifies a TeleCloud block post only. The drive must still check its
    /// entire journal and pending writes before offering permanent removal.
    public let isCleanupCandidate: Bool
}

public struct TelegramDocumentPage: Sendable {
    public let documents: [TelegramDocument]
    public let nextBefore: Int64?
}

public typealias TelegramTransferProgress = @Sendable (_ bytesTransferred: Int64, _ totalBytes: Int64) -> Void

public enum TelegramError: LocalizedError, Equatable, Sendable {
    case libraryUnavailable
    case sessionBusy
    case sessionStorageUnavailable
    case invalidCredentials
    case invalidPhoneNumber
    case invalidCode
    case expiredCode
    case invalidPassword
    case sessionClosed
    case authorizationRequired
    case authorizationFailed(String)
    case unsupportedAuthorization
    case invalidChannel
    case channelNotPrivate
    case channelReadOnly
    case channelHasAutoDelete
    case documentUnavailable
    case unexpectedResponse
    case timedOut
    case rateLimited(seconds: Int)
    case rejected(code: Int)

    public var errorDescription: String? {
        switch self {
        case .libraryUnavailable: "The bundled TDLib library could not be loaded."
        case .sessionBusy: "TeleCloud is using the Telegram session in another process. Try again shortly."
        case .sessionStorageUnavailable: "TeleCloud could not access the local Telegram session directory."
        case .invalidCredentials: "Enter a valid Telegram API ID and API hash."
        case .invalidPhoneNumber: "Telegram rejected the phone number. Include the country code."
        case .invalidCode: "Telegram rejected the verification code."
        case .expiredCode: "The Telegram verification code has expired. Restart sign-in to request a new code."
        case .invalidPassword: "Telegram rejected the two-factor password."
        case .sessionClosed: "The Telegram session closed."
        case .authorizationRequired: "Sign in to Telegram in TeleCloud."
        case .authorizationFailed(let explanation): explanation
        case .unsupportedAuthorization: "Telegram requested a sign-in method that TeleCloud does not support."
        case .invalidChannel: "Choose an existing Telegram broadcast channel."
        case .channelNotPrivate: "Choose a channel with no public username."
        case .channelReadOnly: "You need permission to post in this Telegram channel."
        case .channelHasAutoDelete: "Turn off auto-delete in the Telegram channel before using it for storage."
        case .documentUnavailable: "The Telegram document is missing or unavailable."
        case .unexpectedResponse: "Telegram returned an unexpected response."
        case .timedOut: "Telegram did not respond in time."
        case .rateLimited(let seconds): "Telegram is limiting requests. Try again in \(seconds) seconds."
        case .rejected(let code): "Telegram rejected the request (code \(code))."
        }
    }
}
