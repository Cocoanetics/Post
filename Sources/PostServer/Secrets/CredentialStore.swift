import Foundation

/// IMAP and SMTP logins, one record per server ID and protocol.
///
/// A login is either a password (UTF-8 data) or OAuth credentials (JSON data,
/// marked `isOAuth`); storing one replaces the other. Host, port, username and
/// connection mode are kept as attributes next to the secret.
public final class CredentialStore: Sendable {
    /// Which login a record is. The raw values are the Keychain item descriptions.
    public enum CredentialType: String, Sendable {
        case imap = "Post IMAP"
        case smtp = "Post SMTP"

        var secretKind: SecretKind {
            switch self {
            case .imap: return .imapLogin
            case .smtp: return .smtpLogin
            }
        }
    }

    /// Human-readable tag used to filter Post IMAP credentials.
    public static let itemDescription = "Post IMAP"

    /// `kSecAttrComment` value marking a Keychain item whose data is OAuth JSON.
    public static let oauthComment = "oauth"

    private let store: any SecretStore

    public init(store: any SecretStore = SecretStores.default) {
        self.store = store
    }

    /// Where the logins are kept, e.g. "the login keychain".
    public var displayName: String { store.displayName }

    // MARK: - Passwords

    /// Stores or replaces the password login for a server ID.
    public func store(id: String, host: String, port: Int, username: String, password: String, type: CredentialType = .imap, security: ConnectionSecurity? = nil) throws {
        try store.write(SecretItem(
            kind: type.secretKind,
            account: id,
            attributes: SecretAttributes(host: host, port: port, username: username, security: security),
            data: Data(password.utf8)
        ))
    }

    /// The password login for a server ID, or nil if there is none or it is an OAuth login.
    public func fullCredentials(forLabel id: String, type: CredentialType = .imap) throws -> (credential: FullCredential, password: String)? {
        guard let item = try store.read(type.secretKind, account: id),
              !item.attributes.isOAuth,
              let host = item.attributes.host,
              let username = item.attributes.username,
              let password = String(data: item.data, encoding: .utf8) else {
            return nil
        }
        let credential = FullCredential(
            id: id, host: host, port: item.attributes.port ?? 993, username: username,
            security: item.attributes.security)
        return (credential, password)
    }

    // MARK: - OAuth

    /// Stores or replaces the OAuth login for a server ID. The username is the email address.
    public func storeOAuth(id: String, host: String, port: Int, credentials: OAuthCredentials, type: CredentialType = .imap) throws {
        try store.write(SecretItem(
            kind: type.secretKind,
            account: id,
            attributes: SecretAttributes(host: host, port: port, username: credentials.email, isOAuth: true),
            data: try Self.encode(credentials)
        ))
    }

    /// The OAuth login for a server ID, or nil if there is none or it is a password login.
    public func oauthCredentials(forLabel id: String, type: CredentialType = .imap) throws -> (credential: FullCredential, oauth: OAuthCredentials)? {
        guard let item = try store.read(type.secretKind, account: id),
              item.attributes.isOAuth,
              let host = item.attributes.host,
              let username = item.attributes.username else {
            return nil
        }
        let oauth = try Self.decode(item.data)
        return (FullCredential(id: id, host: host, port: item.attributes.port ?? 993, username: username), oauth)
    }

    /// Replaces the stored OAuth credentials in place, keeping the login's other attributes.
    public func updateOAuth(label: String, credentials: OAuthCredentials, type: CredentialType = .imap) throws {
        guard try store.updateData(try Self.encode(credentials), kind: type.secretKind, account: label, requireOAuth: true) else {
            throw CredentialStoreError.notFoundLabel(label)
        }
    }

    private static func encode(_ credentials: OAuthCredentials) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(credentials)
    }

    private static func decode(_ data: Data) throws -> OAuthCredentials {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OAuthCredentials.self, from: data)
    }

    // MARK: - Both

    /// Deletes the login for a server ID.
    public func delete(label: String, type: CredentialType = .imap) throws {
        guard try store.delete(type.secretKind, account: label) else {
            throw CredentialStoreError.notFoundLabel(label)
        }
    }

    /// Lists the stored logins of one type (without secrets), sorted by server ID.
    public func list(type: CredentialType = .imap) throws -> [StoredCredential] {
        try store.list(type.secretKind)
            .compactMap { entry in
                guard let host = entry.attributes.host, let username = entry.attributes.username else {
                    return nil
                }
                return StoredCredential(
                    id: entry.account, host: host, port: entry.attributes.port ?? 993, username: username,
                    type: type, security: entry.attributes.security, isOAuth: entry.attributes.isOAuth)
            }
            .sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    // MARK: - Types

    public struct FullCredential: Sendable {
        public let id: String
        public let host: String
        public let port: Int
        public let username: String
        /// Stored connection mode; nil for items saved without one.
        public let security: ConnectionSecurity?

        public init(id: String, host: String, port: Int, username: String, security: ConnectionSecurity? = nil) {
            self.id = id
            self.host = host
            self.port = port
            self.username = username
            self.security = security
        }
    }

    public struct StoredCredential: Sendable {
        public let id: String
        public let host: String
        public let port: Int
        public let username: String
        public let type: CredentialType
        public let security: ConnectionSecurity?
        /// The login is an OAuth authorization rather than a password.
        public let isOAuth: Bool

        public init(id: String, host: String, port: Int, username: String, type: CredentialType, security: ConnectionSecurity?, isOAuth: Bool = false) {
            self.id = id
            self.host = host
            self.port = port
            self.username = username
            self.type = type
            self.security = security
            self.isOAuth = isOAuth
        }
    }

    public enum CredentialStoreError: Error, LocalizedError {
        case notFoundLabel(String)

        public var errorDescription: String? {
            switch self {
            case .notFoundLabel(let label):
                return "No credential found for server ID '\(label)'."
            }
        }
    }
}

/// The name this type had while it only wrapped the Keychain.
public typealias KeychainCredentialStore = CredentialStore

/// Keeps OAuth tokens in the account's login record of the secret store.
public struct OAuthCredentialStore: OAuthCredentialStoring {
    private let credentials: CredentialStore

    public init(credentials: CredentialStore = CredentialStore()) {
        self.credentials = credentials
    }

    public func load(_ key: OAuthCredentialKey) throws -> OAuthCredentials? {
        try credentials.oauthCredentials(forLabel: key.label, type: key.service.credentialType)?.oauth
    }

    public func save(_ credentials: OAuthCredentials, for key: OAuthCredentialKey) throws {
        try self.credentials.updateOAuth(label: key.label, credentials: credentials, type: key.service.credentialType)
    }
}

/// The name this type had while it only wrapped the Keychain.
public typealias KeychainOAuthCredentialStore = OAuthCredentialStore

extension OAuthCredentialKey.Service {
    var credentialType: CredentialStore.CredentialType {
        switch self {
        case .imap: return .imap
        case .smtp: return .smtp
        }
    }
}
