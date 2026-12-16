import Foundation
import SwiftMCP

/// A scoped API key as the management tools report it.
@Schema
public struct APIKeyInfo: Codable, Sendable, Equatable {
    /// The key itself (a UUID), sent by clients as their access token.
    public let token: String
    /// The server IDs the key may use.
    public let servers: [String]
    /// What the key may do: imap, smtp.
    public let scopes: [String]
    /// When the key was created, ISO 8601.
    public let createdAt: String

    public init(token: String, servers: [String], scopes: [String], createdAt: String) {
        self.token = token
        self.servers = servers
        self.scopes = scopes
        self.createdAt = createdAt
    }

    init(_ record: APIKeyStore.APIKeyRecord) {
        self.init(
            token: record.token,
            servers: record.allowedServerIDs,
            scopes: record.effectiveScopes.sorted(),
            createdAt: ISO8601DateFormatter().string(from: record.createdAt))
    }
}
