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
    /// Where it is stored, such as "the login keychain", or the configuration file's path.
    public let store: String
    /// The login is a plain-text password in ~/.post.json rather than in the secret store;
    /// `post credential import` moves it. Absent for logins in the secret store.
    public let fromConfigFile: Bool?

    public init(server: String, credentialProtocol: String, host: String, port: Int, username: String, security: String?, isOAuth: Bool, store: String, fromConfigFile: Bool? = nil) {
        self.server = server
        self.credentialProtocol = credentialProtocol
        self.host = host
        self.port = port
        self.username = username
        self.security = security
        self.isOAuth = isOAuth
        self.store = store
        self.fromConfigFile = fromConfigFile
    }
}
