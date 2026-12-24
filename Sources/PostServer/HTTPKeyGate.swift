import Foundation
import Logging

/// The keys the HTTP port admits while it serves remote admin (#82): every API key, and
/// every admin key by the SHA-256 of the key. `PostServer.primeAPIKeyScopes()` keeps it in
/// step with the secret store; the transport's authorization handler reads it synchronously,
/// before any tool runs.
///
/// It also writes the audit line of a request it refuses, since that never reaches a
/// management tool's own. Anyone can send such requests, so of each kind only the first
/// `linesPerWindow` within `window` get a line; the others are counted, and their number is
/// logged when the window ends.
final class HTTPKeyGate: @unchecked Sendable {
    /// What a refused request carried for a key. Kept apart, so a flood of one kind does not
    /// hide the first of another.
    private enum RefusedKey: String, CaseIterable {
        case none = "no key"
        case adminKey = "an admin key that is not valid"
        case other = "a key that is not valid"
    }

    static let linesPerWindow = 5

    private let auditLogger: Logger
    private let window: Duration
    private let lock = NSLock()
    private var apiKeyTokens: Set<String> = []
    private var adminKeyHashes: Set<String> = []
    /// The refusals since the window opened, which the first one does; empty while none is open.
    private var refusals: [RefusedKey: Int] = [:]

    init(auditLogger: Logger, window: Duration = .seconds(60)) {
        self.auditLogger = auditLogger
        self.window = window
    }

    func update(apiKeyTokens: Set<String>, adminKeyHashes: Set<String>) {
        lock.withLock {
            self.apiKeyTokens = apiKeyTokens
            self.adminKeyHashes = adminKeyHashes
        }
    }

    /// Whether `token` is an API key or an admin key.
    func admits(_ token: String) -> Bool {
        let hash = KeyDigest.sha256Hex(token)
        return lock.withLock { apiKeyTokens.contains(token) || adminKeyHashes.contains(hash) }
    }

    /// Writes, or counts, that a request with `token` was refused. The token is not logged.
    func logRefusal(of token: String?) {
        let key: RefusedKey
        if let token {
            key = token.hasPrefix(AdminKeyStore.keyPrefix) ? .adminKey : .other
        } else {
            key = .none
        }
        let (count, opensWindow) = lock.withLock {
            let opensWindow = refusals.isEmpty
            let count = (refusals[key] ?? 0) + 1
            refusals[key] = count
            return (count, opensWindow)
        }
        if count <= Self.linesPerWindow {
            auditLogger.warning("\(Self.line(for: key)).")
        }
        if opensWindow {
            Task { [weak self, window] in
                try? await Task.sleep(for: window)
                self?.endWindow()
            }
        }
    }

    /// Logs how many refusals were only counted, and starts over.
    func endWindow() {
        let counted = lock.withLock {
            defer { refusals = [:] }
            return refusals
        }
        for key in RefusedKey.allCases {
            let more = (counted[key] ?? 0) - Self.linesPerWindow
            if more > 0 {
                auditLogger.warning("\(Self.line(for: key)), \(more) more \(more == 1 ? "time" : "times").")
            }
        }
    }

    /// Starts like the audit line of a management tool refused over HTTP.
    private static func line(for key: RefusedKey) -> String {
        "Refused over HTTP from \"an unknown address\" with \(key.rawValue)"
    }
}
