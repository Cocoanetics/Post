import Crypto
import Foundation

/// Admin keys (#82): the credential a remote client presents to manage API keys and
/// credentials over HTTPS. They are made only over the daemon's socket, and only a SHA-256
/// of each key is stored, so a key is shown once, when it is made, and never again.
///
/// They live in the API keys' namespace of the secret store (`SecretKind.apiKey`), under
/// accounts `admin-…` that no API key (a UUID) can have, with a record that does not decode
/// as an API key's. A Post that predates admin keys therefore skips them. A secret kind of
/// their own would instead make it refuse the whole encrypted store on Linux, which does
/// not decode a kind it does not know.
public final class AdminKeyStore: Sendable {
    /// How every admin key starts, so one is told apart from an API key at a glance.
    public static let keyPrefix = "post-admin-"
    static let accountPrefix = "admin-"

    private let store: any SecretStore

    public init(store: any SecretStore = SecretStores.default) {
        self.store = store
    }

    public struct AdminKeyRecord: Codable, Sendable, Equatable {
        /// The key's ID, `admin-` and 12 hex digits: not secret, it names the key in
        /// listings and the audit log.
        public let id: String
        /// What the key is for, as given when it was made.
        public let label: String?
        /// The SHA-256 of the key, hex. The key itself is not stored.
        public let keySHA256: String
        public let createdAt: Date
    }

    public enum AdminKeyStoreError: Error, LocalizedError, Equatable {
        case notFound(String)
        /// Not the form of an ID, perhaps the key itself, so it is not repeated.
        case invalidID

        public var errorDescription: String? {
            switch self {
            case .notFound(let id):
                return "No admin key with ID '\(id)'."
            case .invalidID:
                return "An admin key is named by its ID (admin-…), as `post admin-key list` shows it, not by the key itself."
            }
        }
    }

    /// Makes a key and stores its record. Returns the record and the key, which only the
    /// caller gets: the store keeps its hash.
    public func create(label: String?) throws -> (record: AdminKeyRecord, key: String) {
        let taken = Set(try store.list(.apiKey).map(\.account))
        var id: String
        repeat {
            id = Self.accountPrefix + Self.randomHex(byteCount: 6)
        } while taken.contains(id)

        let key = Self.keyPrefix + Self.randomHex(byteCount: 32)
        let label = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = AdminKeyRecord(
            id: id, label: label?.isEmpty == false ? label : nil,
            keySHA256: KeyDigest.sha256Hex(key), createdAt: Date())

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try store.write(SecretItem(kind: .apiKey, account: id, data: try encoder.encode(record)))
        return (record, key)
    }

    /// Every admin key, newest first. A record that cannot be read is skipped.
    public func list() throws -> [AdminKeyRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try store.list(.apiKey)
            .filter { Self.isAdminAccount($0.account) }
            .compactMap { entry in
                try? store.read(.apiKey, account: entry.account).map { try decoder.decode(AdminKeyRecord.self, from: $0.data) }
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Deletes the key with this ID. Returns the ID as stored.
    @discardableResult
    public func delete(id: String) throws -> String {
        guard let id = KeyDigest.id(in: id, prefix: Self.accountPrefix) else {
            throw AdminKeyStoreError.invalidID
        }
        guard try store.delete(.apiKey, account: id) else {
            throw AdminKeyStoreError.notFound(id)
        }
        return id
    }

    /// Whether a secret store account of `SecretKind.apiKey` holds an admin key.
    static func isAdminAccount(_ account: String) -> Bool {
        account.hasPrefix(accountPrefix)
    }

    private static func randomHex(byteCount: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<byteCount)
            .map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
    }
}

/// The digests that stand in for keys where the keys themselves must not appear.
enum KeyDigest {
    /// The key ID in `text`, normalized, or nil if it is none: `prefix` and 12 hex digits. What
    /// is not an ID may be the key itself, given by mistake, so callers don't repeat it.
    static func id(in text: String?, prefix: String) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), text.hasPrefix(prefix) else {
            return nil
        }
        let digits = text.utf8.dropFirst(prefix.utf8.count)
        let isHex = digits.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        return digits.count == 12 && isHex ? text : nil
    }

    /// The SHA-256 of `text`, as 64 lowercase hex digits.
    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
