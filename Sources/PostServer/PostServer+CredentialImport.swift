import Foundation
import Logging

// MARK: - Importing the passwords of ~/.post.json (#73)
//
// Plain-text `credentials.password` and `smtp.credentials.password` in ~/.post.json move
// into the secret store only through this explicit import, never on their own. The daemon
// does all of it, so the CLI never reads the passwords: it copies each login into the store,
// reads it back, and only then removes the `password` fields from the file.

extension PostServer {
    /// A login the secret store already holds for a server, without its secret.
    private struct StoredLogin {
        let host: String
        let port: Int
        let username: String
        /// The stored connection mode; nil means it follows the port.
        let security: ConnectionSecurity?
        /// The password of a password login; nil for an OAuth authorization.
        let password: String?
    }

    internal func importCredentialsNow(server: String?, keepConfig: Bool) async throws -> CredentialImportReport {
        let store = credentialStore.displayName
        let fileName = PostConfiguration.displayPath(of: configurationFile)

        guard FileManager.default.fileExists(atPath: configurationFile.path) else {
            if let server {
                throw PostConfigurationError.unknownServer(try Self.normalizedServerID(server))
            }
            return CredentialImportReport(
                servers: [], configFile: fileName, configUpdated: false, backupFile: nil, configError: nil, store: store)
        }
        // One read: the logins and the rewritten file both come from these bytes, and the file
        // is only replaced if it still holds them.
        let original = try Data(contentsOf: configurationFile)
        let file = try JSONDecoder().decode(PostConfiguration.self, from: original)

        let ids: [String]
        if let server {
            let id = try Self.normalizedServerID(server)
            guard file.server(withID: id) != nil else {
                throw PostConfigurationError.unknownServer(id)
            }
            ids = [id]
        } else {
            ids = file.serversWithPasswordsInFile.map(\.id)
        }

        struct Draft {
            let id: String
            var outcome: String
            var moved: [CredentialProtocol] = []
            var alreadyStored: [CredentialProtocol] = []
            var conflicts: [String] = []
            var failure: String?
        }

        var drafts: [Draft] = []
        var passwordsToRemove: [String: Set<CredentialProtocol>] = [:]

        for id in ids {
            guard let configured = file.server(withID: id) else { continue }
            let logins = configured.loginsWithPasswords
            guard !logins.isEmpty else {
                drafts.append(Draft(id: id, outcome: "nothing"))
                continue
            }

            // First decide for every login of the server; change nothing on a conflict.
            var draft = Draft(id: id, outcome: "moved")
            var toCopy: [(CredentialProtocol, PostConfiguration.ServerConfiguration.Credentials)] = []
            for proto in logins {
                guard let login = configured.login(for: proto) else { continue }
                guard let stored = try storedLogin(proto, server: id) else {
                    toCopy.append((proto, login))
                    continue
                }
                if let conflict = Self.conflict(proto, server: id, file: login, stored: stored, store: store, fileName: fileName) {
                    draft.conflicts.append(conflict)
                } else {
                    draft.alreadyStored.append(proto)
                }
            }
            guard draft.conflicts.isEmpty else {
                draft.outcome = "conflict"
                drafts.append(draft)
                logger.warning("Import of the logins of server '\(id)' from \(fileName) skipped: \(draft.conflicts.joined(separator: " "))")
                continue
            }

            // Copy, then read back. On any failure, take back what this server got.
            for (proto, login) in toCopy {
                do {
                    try copyIntoStore(login, protocol: proto, server: id)
                    draft.moved.append(proto)
                } catch {
                    for written in draft.moved + [proto] {
                        try? credentialStore.delete(label: id, type: written.credentialType)
                    }
                    draft.moved = []
                    draft.alreadyStored = []
                    draft.outcome = "failed"
                    draft.failure = "Could not store the \(proto.label) login: \(error.localizedDescription)"
                    logger.error("Import of the logins of server '\(id)' from \(fileName) failed: \(draft.failure ?? "")")
                    break
                }
            }
            if draft.outcome != "failed" {
                if draft.moved.isEmpty {
                    draft.outcome = "alreadyStored"
                }
                if !keepConfig {
                    passwordsToRemove[id] = Set(logins)
                }
                logger.info("Logins of server '\(id)' from \(fileName): moved [\(draft.moved.map(\.label).joined(separator: ", "))], already stored [\(draft.alreadyStored.map(\.label).joined(separator: ", "))].")
            }
            drafts.append(draft)
        }

        // Rewrite the file once, for every server that is done.
        var configUpdated = false
        var backupFile: String?
        var configError: String?
        if !passwordsToRemove.isEmpty {
            do {
                let rewritten = try ConfigurationFileRewriter.removingPasswords(
                    from: original, logins: passwordsToRemove, path: fileName)
                let result = try ConfigurationFileRewriter.replace(
                    configurationFile, with: rewritten, expectedContents: original)
                configUpdated = true
                backupFile = PostConfiguration.displayPath(of: result.backupFile)
                logger.info("Passwords of \(passwordsToRemove.keys.sorted().joined(separator: ", ")) removed from \(fileName); previous file in \(backupFile ?? "").")
            } catch {
                configError = error.localizedDescription
                logger.error("Could not remove the imported passwords from \(fileName): \(error.localizedDescription)")
            }
        }

        let reports = drafts.map { draft in
            let removed = configUpdated && passwordsToRemove[draft.id] != nil
            return ServerCredentialImport(
                server: draft.id,
                outcome: draft.outcome,
                moved: draft.moved.map(\.rawValue),
                alreadyStored: draft.alreadyStored.map(\.rawValue),
                conflicts: draft.conflicts,
                passwordsRemoved: removed,
                summary: Self.summary(
                    of: draft.id, outcome: draft.outcome, moved: draft.moved, alreadyStored: draft.alreadyStored,
                    conflicts: draft.conflicts, failure: draft.failure, removed: removed, keepConfig: keepConfig,
                    configError: configError != nil, store: store, fileName: fileName))
        }

        if drafts.contains(where: { !$0.moved.isEmpty }) || configUpdated {
            await rereadConfigurationAfterImport()
        }

        return CredentialImportReport(
            servers: reports, configFile: fileName, configUpdated: configUpdated, backupFile: backupFile,
            configError: configError, store: store)
    }

    // MARK: Helpers

    /// The login the store holds for a server, as the daemon would use it: for IMAP an OAuth
    /// authorization or a password; for SMTP an SMTP OAuth authorization, an IMAP one that
    /// names an SMTP host, or an SMTP password.
    private func storedLogin(_ proto: CredentialProtocol, server id: String) throws -> StoredLogin? {
        switch proto {
        case .imap:
            if let entry = try credentialStore.oauthCredentials(forLabel: id, type: .imap) {
                return StoredLogin(
                    host: entry.credential.host, port: entry.credential.port, username: entry.oauth.email,
                    security: nil, password: nil)
            }
            if let entry = try credentialStore.fullCredentials(forLabel: id, type: .imap) {
                return StoredLogin(
                    host: entry.credential.host, port: entry.credential.port, username: entry.credential.username,
                    security: entry.credential.security, password: entry.password)
            }
        case .smtp:
            // The same order and values as `IMAPConnectionManager.resolveSMTPCredentials`.
            if let entry = try credentialStore.oauthCredentials(forLabel: id, type: .smtp) {
                return StoredLogin(
                    host: entry.credential.host, port: entry.credential.port, username: entry.oauth.email,
                    security: nil, password: nil)
            }
            if let entry = try credentialStore.oauthCredentials(forLabel: id, type: .imap), let smtpHost = entry.oauth.smtpHost {
                return StoredLogin(
                    host: smtpHost, port: entry.oauth.smtpPort ?? 465, username: entry.oauth.email,
                    security: nil, password: nil)
            }
            if let entry = try credentialStore.fullCredentials(forLabel: id, type: .smtp) {
                return StoredLogin(
                    host: entry.credential.host, port: entry.credential.port, username: entry.credential.username,
                    security: entry.credential.security, password: entry.password)
            }
        }
        return nil
    }

    /// Why the file's login cannot simply be dropped in favour of the stored one, or nil if it can.
    ///
    /// A different host or username is a conflict. For IMAP a different password, port or
    /// connection mode is not: the stored login wins, so the file's was never used. For SMTP the
    /// file's login is the one in use, so a stored password login that differs from it in port,
    /// effective connection mode or password is a conflict too: dropping the file's password would
    /// switch sending to it. A stored OAuth authorization for the same account counts as stored:
    /// sending switches to it, on the port it was set up with.
    private static func conflict(
        _ proto: CredentialProtocol, server id: String,
        file login: PostConfiguration.ServerConfiguration.Credentials, stored: StoredLogin,
        store: String, fileName: String
    ) -> String? {
        let sameHost = login.host.caseInsensitiveCompare(stored.host) == .orderedSame
        let sameUser = login.username == stored.username
        if !sameHost || !sameUser {
            return "\(proto.label): \(store) has \(stored.username) at \(stored.host), \(fileName) has \(login.username) at \(login.host)."
        }
        guard proto == .smtp, let storedPassword = stored.password else {
            return nil
        }
        let fix = """
            To keep the file's login, run `post credential set --server \(id) --protocol smtp` (it takes the \
            values and the password from the file), then import again.
            """
        let fileSecurity = login.security ?? .inferred(port: login.port, isSMTP: true)
        let storedSecurity = stored.security ?? .inferred(port: stored.port, isSMTP: true)
        if login.port != stored.port || fileSecurity != storedSecurity {
            return """
                SMTP: \(store) has \(stored.username) at \(stored.host):\(stored.port) (\(storedSecurity.rawValue)), \
                \(fileName) has port \(login.port) (\(fileSecurity.rawValue)), which is the one used for sending. \(fix)
                """
        }
        if storedPassword != login.password {
            return """
                SMTP: \(store) has a different password for \(stored.username) at \(stored.host) than \(fileName), \
                whose password is the one used for sending. \(fix)
                """
        }
        return nil
    }

    /// Stores the file's login and reads it back; throws if what comes back differs.
    private func copyIntoStore(
        _ login: PostConfiguration.ServerConfiguration.Credentials, protocol proto: CredentialProtocol, server id: String
    ) throws {
        try credentialStore.store(
            id: id, host: login.host, port: login.port, username: login.username, password: login.password,
            type: proto.credentialType, security: login.security)
        guard let readBack = try credentialStore.fullCredentials(forLabel: id, type: proto.credentialType),
              readBack.password == login.password,
              readBack.credential.host == login.host,
              readBack.credential.port == login.port,
              readBack.credential.username == login.username,
              readBack.credential.security == login.security else {
            throw CredentialImportError.readBackMismatch(server: id, credentialProtocol: proto.label)
        }
    }

    /// After an import: the configuration without the moved passwords, for connections made from
    /// now on. Open connections stay; they logged in with the same login.
    private func rereadConfigurationAfterImport() async {
        do {
            let configuration = try PostConfiguration.load(
                from: configurationFile, credentialStore: credentialStore, allowingNoServers: true)
            await connectionManager.updateConfiguration(configuration)
        } catch {
            logger.warning("Could not reread the configuration after the import: \(error.localizedDescription)")
        }
    }

    private static func summary(
        of id: String, outcome: String, moved: [CredentialProtocol], alreadyStored: [CredentialProtocol],
        conflicts: [String], failure: String?, removed: Bool, keepConfig: Bool, configError: Bool,
        store: String, fileName: String
    ) -> String {
        func names(_ logins: [CredentialProtocol]) -> String {
            logins.map(\.label).joined(separator: " and ")
        }
        switch outcome {
        case "nothing":
            return "\(id): no password in \(fileName)."
        case "conflict":
            return "\(id): left unchanged. " + conflicts.joined(separator: " ")
        case "failed":
            return "\(id): left unchanged. \(failure ?? "The import failed.")"
        default:
            var parts: [String] = []
            if !moved.isEmpty {
                parts.append("\(names(moved)) moved into \(store)")
            }
            if !alreadyStored.isEmpty {
                parts.append("\(names(alreadyStored)) already in \(store)")
            }
            let count = moved.count + alreadyStored.count
            let passwords = count == 1 ? "password" : "passwords"
            if keepConfig {
                parts.append("\(fileName) left unchanged (--keep-config)")
            } else if removed {
                parts.append("\(passwords) removed from \(fileName)")
            } else if configError {
                parts.append("\(passwords) still in \(fileName), which could not be rewritten")
            }
            return "\(id): " + parts.joined(separator: "; ") + "."
        }
    }
}

public enum CredentialImportError: Error, LocalizedError, Equatable, Sendable {
    case readBackMismatch(server: String, credentialProtocol: String)

    public var errorDescription: String? {
        switch self {
        case .readBackMismatch(let server, let credentialProtocol):
            return "the \(credentialProtocol) login of server '\(server)' read back from the secret store differs from what was written"
        }
    }
}
