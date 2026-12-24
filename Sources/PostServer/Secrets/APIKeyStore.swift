import Foundation

/// Scoped MCP API keys, one `SecretKind.apiKey` record per token holding the
/// record as JSON (ISO 8601 dates).
public final class APIKeyStore: Sendable {
    /// Keychain service of API key items (see `KeychainSecretStore`).
    public static let itemService = "Post API Keys"
    public static let itemDescription = "Post API Key"

    private let store: any SecretStore

    public init(store: any SecretStore = SecretStores.default) {
        self.store = store
    }

    public struct APIKeyRecord: Codable, Sendable, Equatable {
        public let token: String
        public let allowedServerIDs: [String]
        public let scopes: [String]?  // nil = ["imap"] for backward compatibility
        public let createdAt: Date

        public init(token: String, allowedServerIDs: [String], scopes: [String]?, createdAt: Date) {
            self.token = token
            self.allowedServerIDs = allowedServerIDs
            self.scopes = scopes
            self.createdAt = createdAt
        }

        /// Effective scopes with backward-compatible default
        public var effectiveScopes: Set<String> {
            if let scopes = scopes, !scopes.isEmpty {
                return Set(scopes)
            }
            return ["imap"]  // Default: IMAP-only (safe)
        }
    }

    public enum APIKeyStoreError: Error, LocalizedError {
        case invalidToken
        case notFound(String)
        case idNotFound(String)
        /// Not the form of an ID, perhaps the token itself, so it is not repeated.
        case invalidID

        public var errorDescription: String? {
            switch self {
            case .invalidToken:
                return "Token must be a valid UUID."
            case .notFound(let token):
                return "No API key found for token '\(token)'."
            case .idNotFound(let id):
                return "No API key with ID '\(id)'."
            case .invalidID:
                return "An API key's ID has the form key-…, as `post api-key list` shows it; give a token as the token."
            }
        }
    }

    /// The key's ID: `key-` and the first 12 hex digits of the token's SHA-256. It names a
    /// key in listings and logs without giving the token away, and keys stored before IDs
    /// existed have one too.
    public static func keyID(forToken token: String) -> String {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return idPrefix + String(KeyDigest.sha256Hex(normalized).prefix(12))
    }

    static let idPrefix = "key-"

    public func createKey(allowedServerIDs: [String], scopes: [String]? = nil) throws -> APIKeyRecord {
        let record = APIKeyRecord(
            token: UUID().uuidString.lowercased(),
            allowedServerIDs: Self.normalizeServerIDs(allowedServerIDs),
            scopes: scopes.map { Self.normalizeScopes($0) },
            createdAt: Date()
        )
        try store(record)
        return record
    }

    public func allowedServerIDs(forToken token: String) throws -> [String]? {
        try loadRecord(forToken: Self.normalizedToken(token))?.allowedServerIDs
    }

    /// All keys, newest first. A record that cannot be read is skipped, and admin keys,
    /// which share the namespace (see `AdminKeyStore`), are not API keys.
    public func listKeys() throws -> [APIKeyRecord] {
        try store.list(.apiKey)
            .filter { !AdminKeyStore.isAdminAccount($0.account) }
            .compactMap { try? loadRecord(forToken: $0.account) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Deletes the key with this token. Returns its ID.
    @discardableResult
    public func delete(token: String) throws -> String {
        let normalizedToken = try Self.normalizedToken(token)
        guard try store.delete(.apiKey, account: normalizedToken) else {
            throw APIKeyStoreError.notFound(normalizedToken)
        }
        return Self.keyID(forToken: normalizedToken)
    }

    /// Deletes the key whose `keyID(forToken:)` is `id`. Returns that ID.
    @discardableResult
    public func delete(id: String) throws -> String {
        guard let id = KeyDigest.id(in: id, prefix: Self.idPrefix) else {
            throw APIKeyStoreError.invalidID
        }
        guard let record = try listKeys().first(where: { Self.keyID(forToken: $0.token) == id }) else {
            throw APIKeyStoreError.idNotFound(id)
        }
        return try delete(token: record.token)
    }

    // MARK: - Encoding

    private func store(_ record: APIKeyRecord) throws {
        let token = try Self.normalizedToken(record.token)
        let storedRecord = APIKeyRecord(
            token: token,
            allowedServerIDs: Self.normalizeServerIDs(record.allowedServerIDs),
            scopes: record.scopes.map { Self.normalizeScopes($0) },
            createdAt: record.createdAt
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try store.write(SecretItem(kind: .apiKey, account: token, data: try encoder.encode(storedRecord)))
    }

    private func loadRecord(forToken normalizedToken: String) throws -> APIKeyRecord? {
        guard let item = try store.read(.apiKey, account: normalizedToken) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(APIKeyRecord.self, from: item.data)
    }

    private static func normalizedToken(_ token: String) throws -> String {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard UUID(uuidString: normalized) != nil else {
            throw APIKeyStoreError.invalidToken
        }
        return normalized
    }

    private static func normalizeServerIDs(_ ids: [String]) -> [String] {
        Array(
            Set(
                ids
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        )
        .sorted()
    }

    private static func normalizeScopes(_ scopes: [String]) -> [String] {
        let validScopes = Set(["imap", "smtp"])
        return Array(
            Set(
                scopes
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .filter { validScopes.contains($0) }
            )
        )
        .sorted()
    }
}
