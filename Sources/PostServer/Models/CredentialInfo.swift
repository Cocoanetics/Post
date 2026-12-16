import Foundation
import SwiftMCP

/// A stored IMAP or SMTP login as the management tools report it. Never carries the
/// password or OAuth tokens.
@Schema
public struct CredentialInfo: Codable, Sendable, Equatable {
    /// The server ID the login belongs to.
    public let server: String
    /// Which login it is: imap or smtp.
    public let credentialProtocol: String
    public let host: String
    public let port: Int
    public let username: String
    /// tls or starttls; nil when the mode follows the port.
    public let security: String?
    /// The login is an OAuth authorization rather than a password.
    public let isOAuth: Bool
    /// Where it is stored, such as "the login keychain".
    public let store: String

    public init(server: String, credentialProtocol: String, host: String, port: Int, username: String, security: String?, isOAuth: Bool, store: String) {
        self.server = server
        self.credentialProtocol = credentialProtocol
        self.host = host
        self.port = port
        self.username = username
        self.security = security
        self.isOAuth = isOAuth
        self.store = store
    }
}
