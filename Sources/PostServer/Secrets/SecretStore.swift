import Foundation

/// What a secret is for. Each kind is its own namespace of accounts.
public enum SecretKind: String, Codable, Sendable, CaseIterable {
    /// A scoped MCP API key; the account is the token.
    case apiKey = "api-key"
    /// The IMAP login of a server; the account is the server ID.
    case imapLogin = "imap"
    /// The SMTP login of a server; the account is the server ID.
    case smtpLogin = "smtp"
}

/// The non-secret facts stored next to a secret.
///
/// For logins these are the Keychain item's attributes (server, port, account,
/// type, comment), so the Keychain stays browsable the way it always was.
/// API keys use none of them.
public struct SecretAttributes: Codable, Sendable, Equatable {
    public var host: String?
    public var port: Int?
    public var username: String?
    public var security: ConnectionSecurity?
    /// The data is OAuth credentials as JSON rather than a password.
    /// A server's login slot holds one or the other: writing either replaces the slot.
    public var isOAuth: Bool

    public init(host: String? = nil, port: Int? = nil, username: String? = nil, security: ConnectionSecurity? = nil, isOAuth: Bool = false) {
        self.host = host
        self.port = port
        self.username = username
        self.security = security
        self.isOAuth = isOAuth
    }
}

/// A listed secret: everything but the secret data.
public struct SecretEntry: Sendable, Equatable {
    public var kind: SecretKind
    public var account: String
    public var attributes: SecretAttributes

    public init(kind: SecretKind, account: String, attributes: SecretAttributes = SecretAttributes()) {
        self.kind = kind
        self.account = account
        self.attributes = attributes
    }
}

/// A secret with its data.
public struct SecretItem: Sendable, Equatable {
    public var kind: SecretKind
    public var account: String
    public var attributes: SecretAttributes
    public var data: Data

    public init(kind: SecretKind, account: String, attributes: SecretAttributes = SecretAttributes(), data: Data) {
        self.kind = kind
        self.account = account
        self.attributes = attributes
        self.data = data
    }

    public var entry: SecretEntry {
        SecretEntry(kind: kind, account: account, attributes: attributes)
    }
}

/// Raw storage for Post's secrets: API keys, IMAP/SMTP passwords and OAuth tokens.
///
/// Backends only move bytes and attributes; `APIKeyStore`, `CredentialStore` and
/// `OAuthCredentialStore` decide how each record kind is encoded. Implementations
/// must be safe to call from any thread and must never log secret data.
public protocol SecretStore: Sendable {
    /// Where the secrets live, for messages such as "stored in the login keychain".
    var displayName: String { get }

    /// The secret of `kind` for `account`, or nil if there is none.
    func read(_ kind: SecretKind, account: String) throws -> SecretItem?

    /// Stores `item`, replacing whatever was stored for its kind and account.
    func write(_ item: SecretItem) throws

    /// Replaces only the data of an existing item, keeping its attributes.
    /// With `requireOAuth`, only an item marked OAuth matches.
    /// - Returns: false if there was no matching item.
    @discardableResult
    func updateData(_ data: Data, kind: SecretKind, account: String, requireOAuth: Bool) throws -> Bool

    /// Removes the secret of `kind` for `account`.
    /// - Returns: false if there was none.
    @discardableResult
    func delete(_ kind: SecretKind, account: String) throws -> Bool

    /// Every stored secret of `kind`, without data. The order is unspecified.
    func list(_ kind: SecretKind) throws -> [SecretEntry]
}

public enum SecretStoreError: Error, LocalizedError, Equatable, Sendable {
    /// A Security.framework call failed with this OSStatus.
    case keychain(status: Int32, operation: String)
    /// A file or folder of the store can be read or changed by other users.
    case insecurePermissions(path: String, mode: UInt32, fix: String)
    /// A file or folder of the store belongs to another user.
    case wrongOwner(path: String, owner: UInt32, expected: UInt32)
    /// The path exists but is not the kind of file the store expects (e.g. a symlink).
    case unexpectedFileType(path: String)
    /// The key file does not hold a 32-byte key.
    case invalidKey(path: String)
    /// The store exists but its key does not.
    case missingKey(storePath: String, keyPath: String)
    /// The store could not be decrypted with the key: the key was replaced or the file damaged.
    case cannotDecrypt(path: String)
    /// The store decrypted but its contents are not what Post writes.
    case corruptStore(path: String)
    /// A file system call failed.
    case io(path: String, operation: String, errno: Int32)

    public var errorDescription: String? {
        switch self {
        case .keychain(let status, let operation):
            return "Keychain \(operation) failed with status \(status)."
        case .insecurePermissions(let path, let mode, let fix):
            return "Refusing to use \(path): its mode \(String(mode & 0o7777, radix: 8)) lets other users access it. Run `\(fix)`."
        case .wrongOwner(let path, let owner, let expected):
            return "Refusing to use \(path): it belongs to user \(owner), not to the user running Post (\(expected))."
        case .unexpectedFileType(let path):
            return "Refusing to use \(path): it is not a regular file or folder (symbolic links are not followed)."
        case .invalidKey(let path):
            return "The secret key at \(path) is not a 32-byte key (raw, base64 or hex)."
        case .missingKey(let storePath, let keyPath):
            return "The secret store \(storePath) exists but its key \(keyPath) is missing. Without the key the stored secrets cannot be read: restore the key, or remove the store and add the secrets again."
        case .cannotDecrypt(let path):
            return "The secret store \(path) cannot be decrypted with the current key. The key was replaced or the file is damaged: restore the original key, or remove the store and add the secrets again."
        case .corruptStore(let path):
            return "The secret store \(path) is damaged."
        case .io(let path, let operation, let code):
            return "Could not \(operation) \(path): \(String(cString: strerror(code)))."
        }
    }
}

/// Keeps secrets in memory, for tests.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private struct Key: Hashable {
        let kind: SecretKind
        let account: String
    }

    private let lock = NSLock()
    private var items: [Key: SecretItem] = [:]

    public init(items: [SecretItem] = []) {
        for item in items {
            self.items[Key(kind: item.kind, account: item.account)] = item
        }
    }

    public var displayName: String { "memory" }

    public func read(_ kind: SecretKind, account: String) throws -> SecretItem? {
        lock.withLock { items[Key(kind: kind, account: account)] }
    }

    public func write(_ item: SecretItem) throws {
        lock.withLock { items[Key(kind: item.kind, account: item.account)] = item }
    }

    public func updateData(_ data: Data, kind: SecretKind, account: String, requireOAuth: Bool) throws -> Bool {
        lock.withLock {
            let key = Key(kind: kind, account: account)
            guard var item = items[key], !requireOAuth || item.attributes.isOAuth else { return false }
            item.data = data
            items[key] = item
            return true
        }
    }

    public func delete(_ kind: SecretKind, account: String) throws -> Bool {
        lock.withLock { items.removeValue(forKey: Key(kind: kind, account: account)) != nil }
    }

    public func list(_ kind: SecretKind) throws -> [SecretEntry] {
        lock.withLock { items.values.filter { $0.kind == kind }.map(\.entry) }
    }
}

public enum SecretStores {
    /// The platform's store: the login Keychain where Security.framework exists,
    /// otherwise the encrypted file (see `FileSecretStore.defaultDirectory`).
    public static let `default`: any SecretStore = {
        #if canImport(Security)
        return KeychainSecretStore()
        #else
        return FileSecretStore()
        #endif
    }()
}
