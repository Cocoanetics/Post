import Foundation
import SwiftMCP

/// What `importCredentials` did: one entry per server it looked at. Never carries a password.
@Schema
public struct CredentialImportReport: Codable, Sendable, Equatable {
    /// One entry per server with a password in the configuration file (or the one asked for).
    public let servers: [ServerCredentialImport]
    /// The configuration file, as given (it may be a symlink).
    public let configFile: String
    /// The configuration file was rewritten without the moved passwords.
    public let configUpdated: Bool
    /// The copy of the previous configuration file, when it was rewritten. It still holds
    /// the plain-text passwords.
    public let backupFile: String?
    /// Why the configuration file could not be rewritten, if it could not. The logins were
    /// copied into the store all the same.
    public let configError: String?
    /// Where the logins are now, such as "the login keychain".
    public let store: String

    public init(servers: [ServerCredentialImport], configFile: String, configUpdated: Bool, backupFile: String?, configError: String?, store: String) {
        self.servers = servers
        self.configFile = configFile
        self.configUpdated = configUpdated
        self.backupFile = backupFile
        self.configError = configError
        self.store = store
    }
}

/// The import of one server's logins from the configuration file.
@Schema
public struct ServerCredentialImport: Codable, Sendable, Equatable {
    public let server: String
    /// moved: at least one login was copied into the store; alreadyStored: the store
    /// already had every login; conflict: the store has a different login, so nothing was
    /// changed for this server; failed: a login could not be stored or read back, so nothing
    /// was changed for this server; nothing: the configuration file has no password for it.
    public let outcome: String
    /// Logins (imap, smtp) copied into the store and verified.
    public let moved: [String]
    /// Logins the store already held, so the configuration file's password was not needed.
    public let alreadyStored: [String]
    /// One line per login whose stored version differs from the configuration file.
    public let conflicts: [String]
    /// The configuration file no longer has this server's passwords.
    public let passwordsRemoved: Bool
    /// A one-line summary, such as "work: IMAP and SMTP moved into the login keychain".
    public let summary: String

    public init(server: String, outcome: String, moved: [String], alreadyStored: [String], conflicts: [String], passwordsRemoved: Bool, summary: String) {
        self.server = server
        self.outcome = outcome
        self.moved = moved
        self.alreadyStored = alreadyStored
        self.conflicts = conflicts
        self.passwordsRemoved = passwordsRemoved
        self.summary = summary
    }
}
