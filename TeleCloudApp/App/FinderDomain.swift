import AppKit
import FileProvider

@MainActor
enum FinderDomain {
    static let identifier = NSFileProviderDomainIdentifier("telecloud-storage")

    static func registration() async throws -> NSFileProviderDomain? {
        try await NSFileProviderManager.domains().first { $0.identifier == identifier }
    }

    static func register() async throws {
        guard try await registration() == nil else { return }
        try await NSFileProviderManager.add(
            NSFileProviderDomain(identifier: identifier, displayName: "TeleCloud")
        )
    }

    static func reveal() async throws {
        let manager = try await registeredManager()
        let url = try await manager.getUserVisibleURL(for: .rootContainer)
        guard NSWorkspace.shared.open(url) else {
            throw FinderDomainError.couldNotOpen
        }
    }

    static func remove() async throws -> URL? {
        guard let domain = try await registration() else { return nil }
        return try await NSFileProviderManager.remove(domain, mode: .preserveDirtyUserData)
    }

    static func requestDownloads(_ ids: [UUID], isQueued: (UUID) -> Bool) async throws {
        guard !ids.isEmpty else { return }
        let manager = try await registeredManager()
        var firstFailure: Error?
        for id in ids {
            try Task.checkCancellation()
            guard isQueued(id) else { continue }
            do {
                // Keep the non-Sendable manager on the main actor. This only
                // confirms scheduling, the extension verifies and clears the queue.
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    manager.requestDownloadForItem(withIdentifier: .init(rawValue: id.uuidString)) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    static func signalAuthenticationResolved() async throws {
        let manager = try await registeredManager()
        try await manager.signalErrorResolved(NSFileProviderError(.notAuthenticated))
    }

    static func signalChanges() async throws {
        let manager = try await registeredManager()
        try await manager.signalEnumerator(for: .rootContainer)
        try await manager.signalEnumerator(for: .workingSet)
    }

    private static func registeredManager() async throws -> NSFileProviderManager {
        guard let domain = try await registration(),
              let manager = NSFileProviderManager(for: domain) else {
            throw FinderDomainError.missingDomain
        }
        return manager
    }
}

private enum FinderDomainError: LocalizedError {
    case missingDomain
    case couldNotOpen

    var errorDescription: String? {
        switch self {
        case .missingDomain: "Register TeleCloud with Finder first."
        case .couldNotOpen: "Finder could not open the TeleCloud location."
        }
    }
}
