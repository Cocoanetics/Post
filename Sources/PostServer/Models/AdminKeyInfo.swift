import Foundation
import SwiftMCP

/// An admin key as the management tools report it: never the key itself, except once in
/// `NewAdminKey` when it is made.
@Schema
public struct AdminKeyInfo: Codable, Sendable, Equatable {
    /// The key's ID, `admin-` and 12 hex digits: not secret, it names the key in the audit log.
    public let id: String
    /// What the key is for, as given when it was made.
    public let label: String?
    /// When the key was made, ISO 8601.
    public let createdAt: String

    public init(id: String, label: String?, createdAt: String) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
    }

    init(_ record: AdminKeyStore.AdminKeyRecord) {
        self.init(id: record.id, label: record.label, createdAt: ISO8601DateFormatter().string(from: record.createdAt))
    }
}

/// A newly made admin key. `key` is shown only here: the daemon keeps its hash.
@Schema
public struct NewAdminKey: Codable, Sendable, Equatable {
    /// The admin key, sent as the bearer token of management calls over HTTPS.
    public let key: String
    /// The key's ID, `admin-` and 12 hex digits.
    public let id: String
    /// What the key is for, as given.
    public let label: String?
    /// When the key was made, ISO 8601.
    public let createdAt: String

    public init(key: String, id: String, label: String?, createdAt: String) {
        self.key = key
        self.id = id
        self.label = label
        self.createdAt = createdAt
    }
}
