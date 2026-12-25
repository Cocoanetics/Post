import Foundation
import Logging

/// The keys the HTTP port admits while it serves remote admin (#82): every API key, and
/// every admin key by the SHA-256 of the key. `PostServer.primeAPIKeyScopes()` keeps it in
/// step with the secret store; the transport's authorization handler reads it synchronously,
/// before any tool runs.
///
/// It also writes the audit line of a request it refuses, since that never reaches a
/// management tool's own, and of a client locked out for it. Anyone can cause such lines, so
/// of each kind only the first `linesPerWindow` within `window` are written; the others are
/// counted, and their number is logged when the window ends.
final class HTTPKeyGate: @unchecked Sendable {
    /// The kinds of audit lines: what a refused request carried for a key, and a client locked
    /// out for such requests. Kept apart, so a flood of one kind does not hide the first of
    /// another.
    private enum Event: CaseIterable {
        case noKey, adminKey, otherKey, lockout

        /// The line. A refusal starts like that of a management tool refused over HTTP.
        func line(from address: String) -> String {
            switch self {
            case .noKey: "Refused over HTTP from \(address) with no key"
            case .adminKey: "Refused over HTTP from \(address) with an admin key that is not valid"
            case .otherKey: "Refused over HTTP from \(address) with a key that is not valid"
            case .lockout: "Admin key attempts from \(address) are refused for a while after repeated failures"
            }
        }
    }

    /// How often an event happened in the window, and from where.
    private struct Tally {
        var count = 0
        /// The address of all of them, as a log line shows it; nil once they differ.
        var address: String?
    }

    static let linesPerWindow = 5

    private let auditLogger: Logger
    private let window: Duration
    private let lock = NSLock()
    private var apiKeyTokens: Set<String> = []
    private var adminKeyHashes: Set<String> = []
    /// The events since the window opened, which the first one does; empty while none is open.
    private var tallies: [Event: Tally] = [:]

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
    func logRefusal(of token: String?, from address: String? = nil) {
        guard let token else {
            return log(.noKey, from: address)
        }
        log(token.hasPrefix(AdminKeyStore.keyPrefix) ? .adminKey : .otherKey, from: address)
    }

    /// Writes, or counts, that `address` is locked out for its failed admin keys.
    func logLockout(of address: String) {
        log(.lockout, from: address)
    }

    private func log(_ event: Event, from address: String?) {
        let shown = PostServer.auditValue(address ?? "an unknown address")
        let (count, opensWindow) = lock.withLock {
            let opensWindow = tallies.isEmpty
            var tally = tallies[event] ?? Tally(address: shown)
            tally.count += 1
            if tally.address != shown {
                tally.address = nil
            }
            tallies[event] = tally
            return (tally.count, opensWindow)
        }
        if count <= Self.linesPerWindow {
            auditLogger.warning("\(event.line(from: shown)).")
        }
        if opensWindow {
            Task { [weak self, window] in
                try? await Task.sleep(for: window)
                self?.endWindow()
            }
        }
    }

    /// Logs how many events were only counted, and starts over.
    func endWindow() {
        let counted = lock.withLock {
            defer { tallies = [:] }
            return tallies
        }
        for event in Event.allCases {
            guard let tally = counted[event], tally.count > Self.linesPerWindow else {
                continue
            }
            let more = tally.count - Self.linesPerWindow
            let line = event.line(from: tally.address ?? "several addresses")
            auditLogger.warning("\(line), \(more) more \(more == 1 ? "time" : "times").")
        }
    }
}
