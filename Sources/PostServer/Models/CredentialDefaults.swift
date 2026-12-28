import Foundation
import SwiftMCP

/// What the daemon already knows for a new login, so the CLI asks only for the rest.
/// Says whether a password is known, never what it is.
@Schema
public struct CredentialDefaults: Codable, Sendable, Equatable {
    public let host: String?
    public let port: Int?
    public let username: String?
    /// tls or starttls, if known.
    public let security: String?
    /// The daemon fills in the password from ~/.post.json for this caller, so none has to be entered.
    public let hasPassword: Bool
    /// The port used when none is given: 993 for imap, 465 for smtp.
    public let defaultPort: Int

    public init(host: String?, port: Int?, username: String?, security: String?, hasPassword: Bool, defaultPort: Int) {
        self.host = host
        self.port = port
        self.username = username
        self.security = security
        self.hasPassword = hasPassword
        self.defaultPort = defaultPort
    }
}
