import Foundation
import Logging
import SwiftMCP

/// Errors of the management tools other than authorization (see `ManagementAccessError`).
public enum ManagementError: Error, LocalizedError, Equatable, Sendable {
    case noServers
    case invalidScopes(String)
    case emptyServerID
    case missingValue(field: String, server: String, credentialProtocol: String)
    case invalidPort(Int)
    case invalidSecurity(String)

    public var errorDescription: String? {
        switch self {
        case .noServers:
            return "At least one server ID is required."
        case .invalidScopes(let value):
            return "Invalid scopes '\(value)'. Use 'imap', 'smtp', or both."
        case .emptyServerID:
            return "A server ID is required."
        case .missingValue(let field, let server, let credentialProtocol):
            return "No \(field) given for the \(credentialProtocol) login of server '\(server)', and none is known from ~/.post.json."
        case .invalidPort(let port):
            return "Invalid port \(port). Use 1 to 65535."
        case .invalidSecurity(let value):
            return "Invalid security '\(value)'. Use 'tls' or 'starttls'."
        }
    }
}

// MARK: - Authorization

extension PostServer {
    /// Throws unless the current request came over the Unix socket from a caller the
    /// management policy allows. Reads the peer credentials of this request's own session,
    /// never `lastSocketCaller`, and ignores any API key the request carries.
    internal func assertManagementAllowed() async throws {
        let peer = await Session.current?.peerCredentials
        do {
            try managementAccess.authorize(peer)
        } catch {
            logger.warning("Management call refused (\(peer.map(String.init(describing:)) ?? "not over the Unix socket")).")
            throw error
        }
        if let peer {
            logger.info("Management call over the Unix socket from \(peer)")
        }
    }
}

// MARK: - API keys

extension PostServer {
    internal func createAPIKeyNow(servers: [String], scopes: [String]?) throws -> APIKeyInfo {
        let serverIDs = servers
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !serverIDs.isEmpty else {
            throw ManagementError.noServers
        }

        var scopeList: [String]?
        if let scopes {
            let requested = scopes
                .flatMap { $0.split(separator: ",") }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            let valid = Set(["imap", "smtp"])
            guard !requested.isEmpty, requested.allSatisfy(valid.contains) else {
                throw ManagementError.invalidScopes(scopes.joined(separator: ","))
            }
            scopeList = requested
        }

        let record = try apiKeyStore.createKey(allowedServerIDs: serverIDs, scopes: scopeList)
        // Same step, no suspension in between: the key works on the next request, and the
        // first key makes keys required for every other caller at once.
        let count = try primeAPIKeyScopes()
        logger.info("API key created for servers [\(record.allowedServerIDs.joined(separator: ", "))]; \(count) key(s) now.")
        return APIKeyInfo(record)
    }

    internal func deleteAPIKeyNow(token: String) throws -> String {
        try apiKeyStore.delete(token: token)
        // Same step: the deleted key is refused from the next request on.
        let count = try primeAPIKeyScopes()
        logger.info("API key deleted; \(count) key(s) left.")
        return "API key deleted."
    }
}

// MARK: - Credentials

extension PostServer {
    internal func credentialDefaultsNow(server: String, credentialProtocol: CredentialProtocol) throws -> CredentialDefaults {
        let server = try Self.normalizedServerID(server)
        let fallback = try credentialFallback(server: server, credentialProtocol: credentialProtocol)
        return CredentialDefaults(
            host: fallback.host,
            port: fallback.port,
            username: fallback.username,
            security: fallback.security?.rawValue,
            hasPassword: fallback.password?.isEmpty == false,
            defaultPort: credentialProtocol.defaultPort)
    }

    internal func setCredentialNow(
        server: String,
        credentialProtocol: CredentialProtocol,
        host: String?,
        port: Int?,
        username: String?,
        password: String?,
        security: String?
    ) async throws -> CredentialInfo {
        let server = try Self.normalizedServerID(server)
        let fallback = try credentialFallback(server: server, credentialProtocol: credentialProtocol)

        func required(_ value: String?, _ fallback: String?, field: String) throws -> String {
            if let value = Self.nonEmpty(value) { return value }
            if let fallback = Self.nonEmpty(fallback) { return fallback }
            throw ManagementError.missingValue(field: field, server: server, credentialProtocol: credentialProtocol.rawValue)
        }

        let resolvedHost = try required(host, fallback.host, field: "host")
        let resolvedUsername = try required(username, fallback.username, field: "username")
        // A password is kept as given: only an entirely blank one counts as missing.
        let resolvedPassword: String
        if let password, !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedPassword = password
        } else if let fallbackPassword = fallback.password, !fallbackPassword.isEmpty {
            resolvedPassword = fallbackPassword
        } else {
            throw ManagementError.missingValue(field: "password", server: server, credentialProtocol: credentialProtocol.rawValue)
        }
        let resolvedPort = port ?? fallback.port ?? credentialProtocol.defaultPort
        guard (1...65535).contains(resolvedPort) else {
            throw ManagementError.invalidPort(resolvedPort)
        }
        let resolvedSecurity: ConnectionSecurity?
        if let security = Self.nonEmpty(security) {
            guard let parsed = ConnectionSecurity(rawValue: security.lowercased()) else {
                throw ManagementError.invalidSecurity(security)
            }
            resolvedSecurity = parsed
        } else {
            resolvedSecurity = fallback.security
        }

        try credentialStore.store(
            id: server, host: resolvedHost, port: resolvedPort, username: resolvedUsername,
            password: resolvedPassword, type: credentialProtocol.credentialType, security: resolvedSecurity)
        logger.info("\(credentialProtocol.label) login stored for server '\(server)'.")
        await refreshAfterCredentialChange(serverId: server)

        return CredentialInfo(
            server: server, credentialProtocol: credentialProtocol.rawValue, host: resolvedHost, port: resolvedPort,
            username: resolvedUsername, security: resolvedSecurity?.rawValue, isOAuth: false,
            store: credentialStore.displayName)
    }

    internal func storeOAuthCredentialNow(server: String, host: String, port: Int, credentials: OAuthCredentials) async throws -> CredentialInfo {
        let server = try Self.normalizedServerID(server)
        guard let host = Self.nonEmpty(host) else {
            throw ManagementError.missingValue(field: "host", server: server, credentialProtocol: "imap")
        }
        guard (1...65535).contains(port) else {
            throw ManagementError.invalidPort(port)
        }
        try credentialStore.storeOAuth(id: server, host: host, port: port, credentials: credentials)
        logger.info("OAuth login stored for server '\(server)'.")
        await refreshAfterCredentialChange(serverId: server)

        return CredentialInfo(
            server: server, credentialProtocol: CredentialProtocol.imap.rawValue, host: host, port: port,
            username: credentials.email, security: nil, isOAuth: true, store: credentialStore.displayName)
    }

    internal func deleteCredentialNow(server: String, credentialProtocol: CredentialProtocol) async throws -> String {
        let server = try Self.normalizedServerID(server)
        try credentialStore.delete(label: server, type: credentialProtocol.credentialType)
        logger.info("\(credentialProtocol.label) login deleted for server '\(server)'.")
        await refreshAfterCredentialChange(serverId: server)
        return "\(credentialProtocol.label) credential deleted."
    }

    internal func listCredentialsNow(credentialProtocol: CredentialProtocol?) throws -> [CredentialInfo] {
        let protocols = credentialProtocol.map { [$0] } ?? CredentialProtocol.allCases
        let store = credentialStore.displayName
        let stored = try protocols
            .flatMap { proto in
                try credentialStore.list(type: proto.credentialType).map { stored in
                    CredentialInfo(
                        server: stored.id, credentialProtocol: proto.rawValue, host: stored.host, port: stored.port,
                        username: stored.username, security: stored.security?.rawValue, isOAuth: stored.isOAuth,
                        store: store)
                }
            }
        return (stored + configFileLogins(protocols: protocols))
            .sorted {
                let order = $0.server.localizedCaseInsensitiveCompare($1.server)
                if order != .orderedSame { return order == .orderedAscending }
                if $0.credentialProtocol != $1.credentialProtocol { return $0.credentialProtocol < $1.credentialProtocol }
                // The secret store's login first: it is the one used for IMAP.
                return ($0.fromConfigFile ?? false) == false && ($1.fromConfigFile ?? false)
            }
    }

    /// The logins with a plain-text password in ~/.post.json, without the password. A file that
    /// cannot be read lists none: the stored logins are listed all the same.
    private func configFileLogins(protocols: [CredentialProtocol]) -> [CredentialInfo] {
        guard let file = try? PostConfiguration.loadFile(from: configurationFile) else {
            return []
        }
        let fileName = PostConfiguration.displayPath(of: configurationFile)
        return file.serversWithPasswordsInFile.flatMap { entry in
            entry.logins.filter(protocols.contains).compactMap { proto -> CredentialInfo? in
                guard let login = file.server(withID: entry.id)?.login(for: proto) else { return nil }
                return CredentialInfo(
                    server: entry.id, credentialProtocol: proto.rawValue, host: login.host, port: login.port,
                    username: login.username, security: login.security?.rawValue, isOAuth: false,
                    store: fileName, fromConfigFile: true)
            }
        }
    }

    // MARK: Helpers

    /// What ~/.post.json and, for SMTP, the stored IMAP login already say about a login.
    /// Also refuses a server ID that ~/.post.json does not list when it lists servers, to
    /// catch typos.
    private func credentialFallback(server: String, credentialProtocol: CredentialProtocol) throws -> CredentialProtocol.Fallback {
        try checkKnownServer(server)
        let file = try PostConfiguration.loadFile(from: configurationFile)

        var storedIMAP: (host: String, username: String)?
        if credentialProtocol == .smtp {
            if let entry = try? credentialStore.fullCredentials(forLabel: server) {
                storedIMAP = (entry.credential.host, entry.credential.username)
            } else if let entry = try? credentialStore.oauthCredentials(forLabel: server) {
                storedIMAP = (entry.credential.host, entry.oauth.email)
            }
        }
        return CredentialProtocol.fallbackCredentials(
            for: credentialProtocol, server: file?.server(withID: server), storedIMAP: storedIMAP)
    }

    /// When ~/.post.json lists servers, a new login must be for one of them, or for a server
    /// that already has a stored login.
    private func checkKnownServer(_ server: String) throws {
        guard let file = try PostConfiguration.loadFile(from: configurationFile), !file.servers.isEmpty,
              file.server(withID: server) == nil else {
            return
        }
        let hasStoredLogin = CredentialProtocol.allCases.contains { proto in
            ((try? credentialStore.list(type: proto.credentialType)) ?? []).contains { $0.id == server }
        }
        guard hasStoredLogin else {
            throw PostConfigurationError.unknownServer(server)
        }
    }

    /// After a login was stored or deleted: reread the configuration (a server with only a
    /// stored login appears or goes), close the server's connections and restart its IDLE
    /// watch, so the next use logs in with what is stored now.
    internal func refreshAfterCredentialChange(serverId: String) async {
        do {
            let configuration = try PostConfiguration.load(
                from: configurationFile, credentialStore: credentialStore, allowingNoServers: true)
            await connectionManager.updateConfiguration(configuration)
        } catch {
            // Keep the settings we have; still make sure the server is known after a store.
            logger.warning("Could not reread the configuration after a login change: \(error.localizedDescription)")
            let current = await connectionManager.currentConfiguration()
            var servers = current.servers
            let hasLogin = CredentialProtocol.allCases.contains { proto in
                ((try? credentialStore.list(type: proto.credentialType)) ?? []).contains { $0.id == serverId }
            }
            if servers[serverId] == nil, hasLogin {
                servers[serverId] = PostConfiguration.ServerConfiguration()
            }
            await connectionManager.updateConfiguration(current.replacingServers(servers))
        }

        await connectionManager.dropConnections(for: serverId)

        if let watch = idleWatchTasks.removeValue(forKey: serverId) {
            watch.cancel()
        }
        await startIdleWatches()
    }

    internal static func normalizedServerID(_ server: String) throws -> String {
        guard let id = nonEmpty(server) else {
            throw ManagementError.emptyServerID
        }
        return id
    }

    internal static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
