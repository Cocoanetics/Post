import Foundation

/// The keys the HTTP port admits while it serves remote admin (#82): every API key, and
/// every admin key by the SHA-256 of the key. `PostServer.primeAPIKeyScopes()` keeps it in
/// step with the secret store; the transport's authorization handler reads it synchronously,
/// before any tool runs.
final class HTTPKeyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var apiKeyTokens: Set<String> = []
    private var adminKeyHashes: Set<String> = []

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
}
