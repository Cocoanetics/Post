import Foundation
import SwiftMCP

/// A scoped API key as the management tools report it.
@Schema
public struct APIKeyInfo: Codable, Sendable, Equatable {
    /// The key's ID, `key-` and 12 hex digits: not secret, it names the key to delete it.
    public let id: String
    /// The key itself (a UUID), sent by clients as their access token. Given when the key is
    /// created and in listings over the daemon's socket, never in a listing for a remote admin.
    public let token: String?
    /// The server IDs the key may use.
    public let servers: [String]
    /// What the key may do: imap, smtp.
    public let scopes: [String]
    /// When the key was created, ISO 8601.
    public let createdAt: String

    public init(id: String, token: String?, servers: [String], scopes: [String], createdAt: String) {
        self.id = id
        self.token = token
        self.servers = servers
        self.scopes = scopes
        self.createdAt = createdAt
    }

    /// Reads the answer of a daemon that predates key IDs too, as one still running after an
    /// upgrade does: failing here would lose the token of a key it has just created.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let token = try container.decodeIfPresent(String.self, forKey: .token)
        self.init(
            id: try container.decodeIfPresent(String.self, forKey: .id) ?? token.map(APIKeyStore.keyID(forToken:)) ?? "-",
            token: token,
            servers: try container.decode([String].self, forKey: .servers),
            scopes: try container.decode([String].self, forKey: .scopes),
            createdAt: try container.decode(String.self, forKey: .createdAt))
    }

    init(_ record: APIKeyStore.APIKeyRecord, includingToken: Bool = true) {
        self.init(
            id: APIKeyStore.keyID(forToken: record.token),
            token: includingToken ? record.token : nil,
            servers: record.allowedServerIDs,
            scopes: record.effectiveScopes.sorted(),
            createdAt: ISO8601DateFormatter().string(from: record.createdAt))
    }
}
