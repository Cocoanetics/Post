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
    /// `deleteAPIKey` was given neither or both of a token and an ID.
    case apiKeyToDelete
    /// Someone other than the daemon's own user or root left out the password.
    case passwordRequired(server: String, credentialProtocol: String)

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
        case .apiKeyToDelete:
            return "Name the API key to delete by its token or by its ID (key-…), not both."
        case .passwordRequired(let server, let credentialProtocol):
            return """
                No password given for the \(credentialProtocol) login of server '\(server)'. The daemon fills in \
                the one from ~/.post.json only for its own user and root: for anyone else it could go to a host \
                of the caller's choosing.
                """
        }
    }
}

// MARK: - Authorization

/// What a management tool is asked to do, for the one authorization check and the audit log.
/// `detail` names the targets, never a secret.
///
/// An audit line names the caller first, then the tool, and at most 300 bytes of detail:
/// the unified log cuts long lines, and no argument may push the caller out of one.
struct ManagementAction: Sendable, CustomStringConvertible {
    let tool: String
    let detail: String
    /// The tool is only for callers over the socket: admin keys, importing passwords.
    let socketOnly: Bool

    init(_ tool: String, _ detail: String = "", socketOnly: Bool = false) {
        self.tool = tool
        self.detail = detail
        self.socketOnly = socketOnly
    }

    var description: String {
        detail.isEmpty ? tool : "\(tool) (\(detail.cut(toUTF8Bytes: 300)))"
    }
}

extension PostServer {
    /// The one check every management tool makes: throws unless the current request may run
    /// `action`, and writes the audit log either way. Reads this request's own session, never
    /// `lastSocketCaller`; an API key never counts.
    @discardableResult
    internal func authorizeManagement(_ action: ManagementAction) async throws -> ManagementGrant {
        try authorizeManagement(action, caller: await currentManagementCaller(), now: Date())
    }

    /// `authorizeManagement(_:)` for a caller and a time given explicitly, as tests give them.
    @discardableResult
    internal func authorizeManagement(_ action: ManagementAction, caller: ManagementCaller, now: Date) throws -> ManagementGrant {
        // Failed admin keys count per client once a request gets as far as the key check:
        // HTTPS through a trusted proxy, for a tool a remote admin may use.
        var limitedAddress: String?
        if case .http(let request) = caller, managementAccess.remoteAdmin, !action.socketOnly,
           managementAccess.isHTTPS(request) {
            let address = managementAccess.clientAddress(of: request) ?? "unknown"
            if let until = adminAuthenticationLimiter.withLock({ $0.lockedUntil(address, now: now) }) {
                let seconds = max(1, Int(until.timeIntervalSince(now).rounded(.up)))
                let error = ManagementAccessError.tooManyFailedAttempts(retryAfterSeconds: seconds)
                auditLogger.warning("Refused \(auditDescription(refused: caller)): \(action): \(error.localizedDescription)")
                throw error
            }
            limitedAddress = address
        }

        let grant: ManagementGrant
        do {
            grant = try managementAccess.authorize(caller, socketOnly: action.socketOnly)
        } catch {
            auditLogger.warning("Refused \(auditDescription(refused: caller)): \(action): \(error.localizedDescription)")
            if error as? ManagementAccessError == .adminKeyRequired, let limitedAddress,
               let until = adminAuthenticationLimiter.withLock({ $0.recordFailure(limitedAddress, now: now) }) {
                auditLogger.warning(
                    "Admin key attempts from \(Self.auditValue(limitedAddress)) are refused until \(until) after repeated failures.")
            }
            throw error
        }
        if let limitedAddress {
            adminAuthenticationLimiter.withLock { $0.recordSuccess(limitedAddress) }
        }
        auditLogger.notice("\(Self.auditDescription(granted: grant)): \(action)")
        return grant
    }

    /// How the current request reached the daemon, for `authorizeManagement`.
    internal func currentManagementCaller() async -> ManagementCaller {
        guard let session = Session.current else {
            return .other
        }
        if let peer = await session.peerCredentials {
            return .socket(peer)
        }
        guard await session.transport is HTTPSSETransport else {
            return .other
        }
        let token = await Self.currentAccessToken(session: session)
        // Of the HTTP request this call arrived in, not of its session: one session may send
        // some requests through the proxy and others past it.
        let context = RequestContext.current
        return .http(RemoteManagementRequest(
            peerAddress: context?.peerAddress,
            forwardedProto: context?.httpHeader("X-Forwarded-Proto"),
            forwardedFor: context?.httpHeader("X-Forwarded-For"),
            adminKey: token.flatMap(adminKey(forToken:)),
            presentedToken: token != nil))
    }

    /// The admin key `token` is, if it is one.
    internal func adminKey(forToken token: String) -> AdminKeyInfo? {
        adminKeysByHash[KeyDigest.sha256Hex(token)].map(AdminKeyInfo.init)
    }

    /// Who was admitted, for the audit log.
    static func auditDescription(granted grant: ManagementGrant) -> String {
        switch grant {
        case .socket(let peer):
            return "\(peer) over the Unix socket"
        case .remote(let id, let label, let address):
            let name = label.map { "\(id) (\(auditValue($0)))" } ?? id
            return "admin key \(name) from \(auditValue(address ?? "an unknown address")) over HTTPS"
        }
    }

    /// Who was refused, for the audit log: never more than the policy believes of a request.
    func auditDescription(refused caller: ManagementCaller) -> String {
        switch caller {
        case .socket(let peer):
            return "from \(peer) over the Unix socket"
        case .other:
            return "from a caller neither over the Unix socket nor over HTTP"
        case .http(let request):
            let key = request.adminKey.map { "admin key \($0.id)" }
                ?? (request.presentedToken ? "a token that is no admin key" : "no token")
            let address = managementAccess.clientAddress(of: request) ?? "an unknown address"
            return "over HTTP from \(Self.auditValue(address)) with \(key)"
        }
    }

    /// A value from a caller as a log line shows it: quoted, in printable ASCII with everything
    /// else escaped, and cut after 200 bytes, so it can neither forge nor flood log lines.
    ///
    /// Counted in bytes, not Characters: a letter with any number of combining accents is one
    /// Character. All of non-ASCII is escaped because it has line breaks of its own (U+0085,
    /// U+2028) and marks that reorder what a terminal shows.
    static func auditValue(_ value: String?) -> String {
        guard let value else {
            return "-"
        }
        var shown = ""
        for scalar in value.unicodeScalars {
            let next = scalar.escaped(asASCII: true)
            guard shown.utf8.count + next.utf8.count <= 200 else {
                return "\"\(shown)…\""
            }
            shown += next
        }
        return "\"\(shown)\""
    }

    /// A list from a caller as a log line shows it, at most 20 values.
    static func auditList(_ values: [String]) -> String {
        let shown = values.prefix(20).map { auditValue($0) }
        return "[" + shown.joined(separator: ", ") + (values.count > shown.count ? ", …" : "") + "]"
    }
}

private extension String {
    /// The string's start in at most `limit` bytes of UTF-8, then an ellipsis if that cut it.
    func cut(toUTF8Bytes limit: Int) -> String {
        guard utf8.count > limit else {
            return self
        }
        var end = utf8.index(startIndex, offsetBy: limit)
        while end.samePosition(in: unicodeScalars) == nil {
            end = utf8.index(before: end)
        }
        return String(unicodeScalars[..<end]) + "…"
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
        auditLogger.notice("API key \(APIKeyStore.keyID(forToken: record.token)) created.")
        // Same step, no suspension in between: the key works on the next request, and the
        // first key makes keys required for every other caller at once.
        let count = try primeAPIKeyScopes()
        logger.info("API key created for servers \(Self.auditList(record.allowedServerIDs)); \(count) key(s) now.")
        return APIKeyInfo(record)
    }

    /// The API keys with their IDs, and with their tokens only for a caller over the socket:
    /// a remote admin never gets a token back.
    internal func listAPIKeysNow(grant: ManagementGrant) throws -> [APIKeyInfo] {
        try apiKeyStore.listKeys().map { APIKeyInfo($0, includingToken: !grant.isRemote) }
    }

    internal func deleteAPIKeyNow(token: String?, id: String?) throws -> String {
        let deleted: String
        switch (token, id) {
        case (let token?, nil):
            deleted = try apiKeyStore.delete(token: token)
        case (nil, let id?):
            deleted = try apiKeyStore.delete(id: id)
        default:
            throw ManagementError.apiKeyToDelete
        }
        auditLogger.notice("API key \(deleted) deleted.")
        // Same step: the deleted key is refused from the next request on.
        let count = try primeAPIKeyScopes()
        logger.info("API key deleted; \(count) key(s) left.")
        return "API key deleted."
    }
}

// MARK: - Admin keys

extension PostServer {
    internal func createAdminKeyNow(label: String?) throws -> NewAdminKey {
        let (record, key) = try adminKeyStore.create(label: label)
        auditLogger.notice("Admin key \(record.id) created.")
        // Same step, no suspension in between: the key works on the next request.
        _ = try primeAPIKeyScopes()
        return NewAdminKey(
            key: key, id: record.id, label: record.label,
            createdAt: ISO8601DateFormatter().string(from: record.createdAt))
    }

    internal func deleteAdminKeyNow(id: String) throws -> String {
        let deleted = try adminKeyStore.delete(id: id)
        auditLogger.notice("Admin key \(deleted) deleted.")
        // Same step: the deleted key is refused from the next request on.
        _ = try primeAPIKeyScopes()
        return "Admin key deleted."
    }
}

// MARK: - Credentials

extension PostServer {
    /// Whether the daemon fills in a password from `~/.post.json` for the caller: only for its
    /// own user and root. Anyone else could name a host of their own and have it sent there.
    private func fillsInPassword(for grant: ManagementGrant) -> Bool {
        guard case .socket(let peer) = grant else {
            return false
        }
        return managementAccess.isDaemonUser(peer)
    }

    /// - Parameter grant: Who asks. A password counts as known only if `setCredentialNow` would
    ///   fill it in for them.
    internal func credentialDefaultsNow(
        server: String, credentialProtocol: CredentialProtocol, grant: ManagementGrant
    ) throws -> CredentialDefaults {
        let server = try Self.normalizedServerID(server)
        let fallback = try credentialFallback(server: server, credentialProtocol: credentialProtocol)
        return CredentialDefaults(
            host: fallback.host,
            port: fallback.port,
            username: fallback.username,
            security: fallback.security?.rawValue,
            hasPassword: fillsInPassword(for: grant) && fallback.password?.isEmpty == false,
            defaultPort: credentialProtocol.defaultPort)
    }

    /// - Parameter grant: Who is storing it. Only the daemon's own user and root may leave out
    ///   the password (see `fillsInPassword(for:)`).
    internal func setCredentialNow(
        server: String,
        credentialProtocol: CredentialProtocol,
        host: String?,
        port: Int?,
        username: String?,
        password: String?,
        security: String?,
        grant: ManagementGrant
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
        } else if !fillsInPassword(for: grant) {
            throw ManagementError.passwordRequired(server: server, credentialProtocol: credentialProtocol.rawValue)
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
        logger.info("\(credentialProtocol.label) login stored for server \(Self.auditValue(server)).")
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
        logger.info("OAuth login stored for server \(Self.auditValue(server)).")
        await refreshAfterCredentialChange(serverId: server)

        return CredentialInfo(
            server: server, credentialProtocol: CredentialProtocol.imap.rawValue, host: host, port: port,
            username: credentials.email, security: nil, isOAuth: true, store: credentialStore.displayName)
    }

    internal func deleteCredentialNow(server: String, credentialProtocol: CredentialProtocol) async throws -> String {
        let server = try Self.normalizedServerID(server)
        try credentialStore.delete(label: server, type: credentialProtocol.credentialType)
        logger.info("\(credentialProtocol.label) login deleted for server \(Self.auditValue(server)).")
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
