import FileProvider
import Foundation
import TeleCloudCore
import TelegramKit

// File Provider observers and completion handlers support background execution.
// The Objective-C interfaces omit Sendable annotations for these callbacks.
private struct FileProviderOperation: @unchecked Sendable {
    let run: () async -> Void
}

final class FileProviderTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var active: [UUID: Task<Void, Never>] = [:]
    private var invalidated = false

    @discardableResult
    func start(progress: Progress? = nil, _ operation: @escaping () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let work = FileProviderOperation(run: operation)
        return lock.withLock {
            let task = Task { [weak self] in
                await work.run()
                self?.finish(id, progress: progress)
            }
            if invalidated {
                task.cancel()
            } else {
                active[id] = task
            }
            progress?.cancellationHandler = { task.cancel() }
            if progress?.isCancelled == true { task.cancel() }
            return task
        }
    }

    func invalidate() {
        let tasks = lock.withLock {
            invalidated = true
            let tasks = Array(active.values)
            active.removeAll()
            return tasks
        }
        tasks.forEach { $0.cancel() }
    }

    private func finish(_ id: UUID, progress: Progress?) {
        lock.withLock {
            active.removeValue(forKey: id)
            progress?.cancellationHandler = nil
        }
    }
}

enum ProviderFailure {
    static func error(_ code: NSFileProviderError.Code) -> NSError {
        NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
    }

    static func mapped(_ cause: Error, missingIdentifier: NSFileProviderItemIdentifier) -> NSError {
        if cause is CancellationError {
            return CocoaError(.userCancelled) as NSError
        }
        if let driveError = cause as? DriveError {
            switch driveError {
            case .missing:
                return NSError.fileProviderErrorForNonExistentItem(withIdentifier: missingIdentifier)
            case .unconfigured, .keychain:
                return error(.notAuthenticated)
            case .lowDisk:
                return CocoaError(.fileWriteOutOfSpace) as NSError
            case .paused:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.Code.serverUnreachable.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: driveError.localizedDescription]
                )
            case .busy:
                return error(.providerDomainTemporarilyUnavailable)
            case .directoryNotEmpty:
                return error(.directoryNotEmpty)
            case .invalidName:
                return CocoaError(.fileWriteInvalidFileName) as NSError
            case .unsupported:
                return CocoaError(.featureUnsupported) as NSError
            case .missingKey:
                return CocoaError(.fileReadNoPermission, userInfo: [
                    NSLocalizedDescriptionKey: driveError.localizedDescription
                ]) as NSError
            case .conflict, .integrity, .inconsistent:
                return CocoaError(.xpcConnectionReplyInvalid, userInfo: [
                    NSLocalizedDescriptionKey: driveError.localizedDescription
                ]) as NSError
            case .collision, .database:
                return CocoaError(.xpcConnectionReplyInvalid) as NSError
            @unknown default:
                return CocoaError(.xpcConnectionReplyInvalid) as NSError
            }
        }

        if let telegramError = cause as? TelegramError {
            switch telegramError {
            case .authorizationRequired, .authorizationFailed, .invalidCredentials, .sessionClosed:
                return error(.notAuthenticated)
            case .sessionBusy, .rateLimited:
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.Code.providerDomainTemporarilyUnavailable.rawValue,
                    userInfo: [NSLocalizedDescriptionKey: telegramError.localizedDescription]
                )
            case .timedOut:
                return error(.serverUnreachable)
            case .documentUnavailable:
                return CocoaError(.fileReadUnknown, userInfo: [
                    NSLocalizedDescriptionKey: telegramError.localizedDescription
                ]) as NSError
            default:
                return CocoaError(.xpcConnectionReplyInvalid) as NSError
            }
        }

        let underlying = cause as NSError
        switch underlying.domain {
        case NSFileProviderErrorDomain, NSCocoaErrorDomain:
            return underlying
        case NSURLErrorDomain:
            return error(.serverUnreachable)
        default:
            return CocoaError(.xpcConnectionReplyInvalid) as NSError
        }
    }
}
