#if canImport(Security)
import Foundation
import Security

/// Recursive so `write` can delete the old item while holding the lock.
private let keychainLock = NSRecursiveLock()

/// Keeps secrets in the user's default (login) keychain, as Post always has.
///
/// The items are exactly the ones earlier versions wrote, so existing setups keep
/// working without a migration:
///
/// - API keys: generic passwords, service `Post API Keys`, description `Post API Key`,
///   account = the token, data = the record as JSON.
/// - IMAP/SMTP logins: internet passwords, description `Post IMAP` / `Post SMTP`,
///   label = the server ID, server/port/account = host/port/username, a protocol
///   derived from the port, `kSecAttrType` 'tls ' / 'stls' when a connection mode was
///   chosen, data = the password as UTF-8. OAuth logins carry `kSecAttrComment = "oauth"`,
///   their account is the email address and their data the OAuth credentials as JSON.
///
/// Note: Older versions of Post used a dedicated keychain file `~/.post.keychain-db`.
/// That approach requires deprecated `SecKeychain*` APIs and can lead to repeated
/// SecurityAgent prompts if the custom keychain is locked.
public struct KeychainSecretStore: SecretStore {
    public static let apiKeyService = "Post API Keys"
    public static let apiKeyDescription = "Post API Key"
    public static let imapDescription = "Post IMAP"
    public static let smtpDescription = "Post SMTP"
    /// `kSecAttrComment` value marking an item whose data is OAuth JSON, not a password.
    public static let oauthComment = "oauth"

    public init() {}

    public var displayName: String { "the login keychain" }

    // MARK: - SecretStore

    public func read(_ kind: SecretKind, account: String) throws -> SecretItem? {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        var query = Self.itemQuery(kind, account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        if kind != .apiKey {
            query[kSecReturnAttributes as String] = true
        }

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.keychain(status: status, operation: "find")
        }

        if kind == .apiKey {
            guard let data = result as? Data else {
                throw SecretStoreError.keychain(status: status, operation: "find")
            }
            return SecretItem(kind: kind, account: account, data: data)
        }

        guard let attrs = result as? [String: Any] else {
            throw SecretStoreError.keychain(status: status, operation: "find")
        }
        guard let data = attrs[kSecValueData as String] as? Data else {
            return nil
        }
        return SecretItem(kind: kind, account: account, attributes: Self.attributes(from: attrs), data: data)
    }

    public func write(_ item: SecretItem) throws {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        switch item.kind {
        case .apiKey:
            // Update in place; add if missing.
            let query = Self.itemQuery(.apiKey, account: item.account)
            let update: [String: Any] = [kSecValueData as String: item.data]
            let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if updateStatus == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = item.data
                let addStatus = SecItemAdd(add as CFDictionary, nil)
                guard addStatus == errSecSuccess else {
                    throw SecretStoreError.keychain(status: addStatus, operation: "add")
                }
                return
            }
            guard updateStatus == errSecSuccess else {
                throw SecretStoreError.keychain(status: updateStatus, operation: "update")
            }

        case .imapLogin, .smtpLogin:
            // Delete the existing item, then add, so every attribute is replaced.
            _ = try? delete(item.kind, account: item.account)

            let attributes = item.attributes
            let port = attributes.port ?? 993
            var add: [String: Any] = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrServer as String: attributes.host ?? "",
                kSecAttrPort as String: port,
                kSecAttrAccount as String: attributes.username ?? "",
                kSecAttrProtocol as String: Self.protocolAttribute(for: port, kind: item.kind),
                kSecAttrLabel as String: item.account,
                kSecAttrDescription as String: Self.description(for: item.kind),
                kSecValueData as String: item.data
            ]
            if attributes.isOAuth {
                add[kSecAttrComment as String] = Self.oauthComment
            } else if let security = attributes.security {
                add[kSecAttrType as String] = Self.typeCode(for: security)
            }

            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw SecretStoreError.keychain(status: status, operation: "add")
            }
        }
    }

    public func updateData(_ data: Data, kind: SecretKind, account: String, requireOAuth: Bool) throws -> Bool {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        var query = Self.itemQuery(kind, account: account)
        if requireOAuth {
            query[kSecAttrComment as String] = Self.oauthComment
        }
        let update: [String: Any] = [kSecValueData as String: data]

        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.keychain(status: status, operation: "update")
        }
        return true
    }

    public func delete(_ kind: SecretKind, account: String) throws -> Bool {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        let status = SecItemDelete(Self.itemQuery(kind, account: account) as CFDictionary)
        if status == errSecItemNotFound {
            return false
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.keychain(status: status, operation: "delete")
        }
        return true
    }

    public func list(_ kind: SecretKind) throws -> [SecretEntry] {
        keychainLock.lock()
        defer { keychainLock.unlock() }

        var query: [String: Any]
        switch kind {
        case .apiKey:
            query = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: Self.apiKeyService,
                kSecAttrDescription as String: Self.apiKeyDescription
            ]
        case .imapLogin, .smtpLogin:
            query = [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrDescription as String: Self.description(for: kind)
            ]
        }
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw SecretStoreError.keychain(status: status, operation: "list")
        }

        return items.compactMap { attrs in
            switch kind {
            case .apiKey:
                guard let token = attrs[kSecAttrAccount as String] as? String else { return nil }
                return SecretEntry(kind: kind, account: token)
            case .imapLogin, .smtpLogin:
                let label = attrs[kSecAttrLabel as String] as? String ?? ""
                return SecretEntry(kind: kind, account: label, attributes: Self.attributes(from: attrs))
            }
        }
    }

    // MARK: - Item encoding

    /// The query that identifies one item.
    private static func itemQuery(_ kind: SecretKind, account: String) -> [String: Any] {
        switch kind {
        case .apiKey:
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: apiKeyService,
                kSecAttrAccount as String: account,
                kSecAttrDescription as String: apiKeyDescription
            ]
        case .imapLogin, .smtpLogin:
            return [
                kSecClass as String: kSecClassInternetPassword,
                kSecAttrLabel as String: account,
                kSecAttrDescription as String: description(for: kind)
            ]
        }
    }

    private static func description(for kind: SecretKind) -> String {
        switch kind {
        case .apiKey: return apiKeyDescription
        case .imapLogin: return imapDescription
        case .smtpLogin: return smtpDescription
        }
    }

    private static func attributes(from attrs: [String: Any]) -> SecretAttributes {
        SecretAttributes(
            host: attrs[kSecAttrServer as String] as? String,
            port: attrs[kSecAttrPort as String] as? Int,
            username: attrs[kSecAttrAccount as String] as? String,
            security: security(from: attrs),
            isOAuth: attrs[kSecAttrComment as String] as? String == oauthComment
        )
    }

    /// `kSecAttrType` four-char codes recording the connection mode ('tls ' / 'stls').
    private static func typeCode(for security: ConnectionSecurity) -> Int {
        switch security {
        case .tls: return 0x746C_7320
        case .starttls: return 0x7374_6C73
        }
    }

    private static func security(from attrs: [String: Any]) -> ConnectionSecurity? {
        guard let code = (attrs[kSecAttrType as String] as? NSNumber)?.intValue else { return nil }
        return ConnectionSecurity.allCases.first { typeCode(for: $0) == code }
    }

    private static func protocolAttribute(for port: Int, kind: SecretKind) -> CFString {
        switch kind {
        case .smtpLogin:
            // Security framework only defines kSecAttrProtocolSMTP (no SMTPS variant).
            return kSecAttrProtocolSMTP
        default:
            return port == 143 ? kSecAttrProtocolIMAP : kSecAttrProtocolIMAPS
        }
    }
}
#endif
