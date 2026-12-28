#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import Logging
import SwiftMCP
import SwiftMail
import SwiftTextHTML
import Synchronization

public enum PostServerError: Error, LocalizedError, Sendable {
    case invalidLimit(Int)
    case invalidUID(Int)
    case invalidUIDSet(String)
    case invalidDate(String, String)
    case invalidFlagOperation(String)
    case invalidFlags(String)
    case invalidAddress(String)
    case messageNotFound(uid: Int, mailbox: String)
    case noAttachments(uid: Int)
    case attachmentNotFound(filename: String, uid: Int)
    case attachmentContentIdNotFound(contentId: String, uid: Int)
    case attachmentDataMissing(filename: String)
    case noIdleEnabledServers
    case emptyBody(uid: Int)
    case attachmentPathsRequireSocket
    case fileNotFound(String)
    case noGlobMatches(String)
    case unsupportedPlatform(String)
    case noSession
    case apiKeyRequired
    case invalidAPIKey
    case serverAccessDenied(serverId: String)
    case scopeRequired(scope: String)
    case noDraftsFolder(serverId: String)

    public var errorDescription: String? {
        switch self {
        case .invalidLimit(let value):
            return "Limit must be greater than zero. Received: \(value)."
        case .invalidUID(let uid):
            return "UID must be between 1 and \(UInt32.max). Received: \(uid)."
        case .invalidUIDSet(let value):
            return "Invalid UID set '\(value)'. Use comma-separated values or ranges (e.g. 1,2,5-9)."
        case .invalidDate(let field, let value):
            return "Invalid ISO 8601 date for \(field): '\(value)'."
        case .invalidFlagOperation(let operation):
            return "Invalid flag operation '\(operation)'. Use 'add' or 'remove'."
        case .invalidFlags(let flags):
            return "Invalid flag list '\(flags)'. Use comma-separated names like seen,flagged,custom."
        case .invalidAddress(let value):
            return "Could not parse email address from '\(value)'. Use 'addr@example.com' or 'Name <addr@example.com>'."
        case .messageNotFound(let uid, let mailbox):
            return "Message UID \(uid) was not found in mailbox '\(mailbox)'."
        case .noAttachments(let uid):
            return "Message UID \(uid) has no attachments."
        case .attachmentNotFound(let filename, let uid):
            return "Attachment '\(filename)' not found in message UID \(uid)."
        case .attachmentContentIdNotFound(let contentId, let uid):
            return "Attachment with Content-ID '\(contentId)' not found in message UID \(uid)."
        case .attachmentDataMissing(let filename):
            return "Could not decode attachment data for '\(filename)'."
        case .noIdleEnabledServers:
            return "No servers configured with `idle: true` in ~/.post.json."
        case .emptyBody(let uid):
            return "Message UID \(uid) has no text or HTML body to export."
        case .attachmentPathsRequireSocket:
            return "Draft attachment paths require an authorized local caller. Use the `post` command on the daemon machine over its Unix socket."
        case .fileNotFound(let path):
            return "File not found: '\(path)'."
        case .noGlobMatches(let pattern):
            return "No files matched the pattern '\(pattern)'."
        case .unsupportedPlatform(let reason):
            return reason
        case .noSession:
            return "No active MCP session."
        case .apiKeyRequired:
            return "API key is required."
        case .invalidAPIKey:
            return "Invalid API key."
        case .serverAccessDenied(let serverId):
            return "API key is not authorized for server '\(serverId)'."
        case .scopeRequired(let scope):
            return "API key does not have required scope: '\(scope)'."
        case .noDraftsFolder(let serverId):
            return "No Drafts folder found on server '\(serverId)'. The server must have a mailbox with the \\Drafts special-use flag."
        }
    }
}

@MCPServer(name: "Post", generateClient: true)
public actor PostServer {
    /// Override macro-generated version with the shared version constant.
    public nonisolated var serverVersion: String { postVersion }

    internal struct HookAttachmentPayload: Encodable, Sendable {
        let filename: String
        let contentType: String
        let disposition: String?
        let section: String
        let contentId: String?
        let encoding: String?
        let size: Int?

        private enum CodingKeys: String, CodingKey {
            case filename
            case contentType
            case disposition
            case section
            case contentId
            case encoding
            case size
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(filename, forKey: .filename)
            try container.encode(contentType, forKey: .contentType)
            try container.encodeIfPresent(disposition, forKey: .disposition)
            try container.encode(section, forKey: .section)
            try container.encodeIfPresent(contentId, forKey: .contentId)
            try container.encodeIfPresent(encoding, forKey: .encoding)
            try container.encodeIfPresent(size, forKey: .size)
        }
    }

    internal struct HookMessagePayload: Encodable, Sendable {
        let uid: Int
        let mailbox: String
        let from: String
        let to: [String]
        let replyTo: String?
        let date: Date
        let subject: String
        let markdown: String?
        let unicodeAbuse: String?
        let flags: [String]
        let attachments: [HookAttachmentPayload]
        let headers: [String: String]

        private enum CodingKeys: String, CodingKey {
            case uid
            case from
            case to
            case date
            case subject
            case markdown
            case unicodeAbuse
            case flags
            case attachments
            case headers
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(uid, forKey: .uid)
            try container.encode(from, forKey: .from)
            try container.encode(to, forKey: .to)
            try container.encode(date, forKey: .date)
            try container.encode(subject, forKey: .subject)
            try container.encode(markdown ?? "", forKey: .markdown)
            try container.encodeIfPresent(unicodeAbuse, forKey: .unicodeAbuse)
            try container.encode(flags, forKey: .flags)
            try container.encode(attachments, forKey: .attachments)
            try container.encode(headers, forKey: .headers)
        }
    }

    internal struct HookPayload: Encodable, Sendable {
        let server: String
        let mailbox: String
        let message: HookMessagePayload
    }

    internal var connectionManager: IMAPConnectionManager
    /// One lock per account, held for a whole operation on its primary connection, and the
    /// leases for its extra connections. They live here, not in the connection manager, so a
    /// configuration reload that replaces the manager keeps them: an operation that started
    /// before the reload and one that starts after it still exclude each other.
    private var primaryLocks: [String: AsyncSerialLock] = [:]
    private var extraConnectionPools: [String: ConnectionSlotPool] = [:]
    internal let apiKeyStore: APIKeyStore
    /// The logins, kept in the same secret store as the API keys. Only the daemon reads or
    /// writes it; the CLI manages it through the management tools.
    internal let credentialStore: CredentialStore
    /// `~/.post.json`, reread when a login changes and on reload.
    internal let configurationFile: URL
    // Narrow test seams: observe the attachment filesystem boundary and replace mail delivery.
    internal var attachmentFileAccess: (@Sendable (String) -> Void)?
    internal var draftWriter: (@Sendable (Email, String?) async throws -> DraftResult)?

    internal func configureDraftTesting(
        fileAccess: @escaping @Sendable (String) -> Void,
        writer: @escaping @Sendable (Email, String?) async throws -> DraftResult
    ) {
        attachmentFileAccess = fileAccess
        draftWriter = writer
    }

    internal static func authorizeAttachmentPaths(peer: PeerCredentials?, policy: ManagementAccessPolicy) throws {
        guard let peer, policy.isDaemonUser(peer) else {
            throw PostServerError.attachmentPathsRequireSocket
        }
    }

    /// Who may call the management tools: over the Unix socket, or an admin key over HTTPS.
    internal let managementAccess: ManagementAccessPolicy
    /// The admin keys of remote admin (#82), in the same secret store; only hashes are kept.
    internal let adminKeyStore: AdminKeyStore
    /// The admin keys by the SHA-256 of the key, loaded with the API keys.
    internal var adminKeysByHash: [String: AdminKeyStore.AdminKeyRecord] = [:]
    /// Failed admin key attempts per client address, at the HTTP port and in the management
    /// tools. Behind a lock, since the port refuses a request without awaiting the actor.
    internal nonisolated let adminAuthenticationLimiter = Mutex(AdminAuthenticationLimiter())
    /// The keys an HTTP port that serves remote admin admits (see `authorizeHTTPRequest`).
    internal nonisolated let httpKeyGate: HTTPKeyGate
    private var scopedServerIDsByToken: [String: Set<String>] = [:]
    private var scopesByToken: [String: Set<String>] = [:]
    private var apiKeyScopesPrimed = false
    private var apiKeyRequiredForMCP = false
    /// The kernel-reported identity of the latest caller over the Unix socket, for
    /// diagnostics (nil until one called, and for callers over any other transport).
    internal private(set) var lastSocketCaller: PeerCredentials?
    internal let logger = Logger(label: "com.cocoanetics.Post.PostServer")
    /// Every management call, admitted or refused: who, what and from where, never a secret.
    /// At `.notice` and above, which the unified log on macOS keeps on disk.
    internal let auditLogger: Logger

    internal var idleWatchTasks: [String: Task<Void, Never>] = [:]
    private static let idleDiagnosticLogger = Logger(label: "com.cocoanetics.Post.IDLE.Diagnostics")

    /// Emits IDLE diagnostics through swift-log so daemon log routing can handle persistence.
    internal static func logDiagnostic(_ message: String) {
        let logger = idleDiagnosticLogger
        if message.hasPrefix("ERROR ") {
            logger.error("\(message)")
        } else {
            logger.trace("\(message)")
        }
    }

    /// Creates the server.
    ///
    /// - Parameters:
    ///   - configuration: The servers and settings to start with.
    ///   - secretStore: Where API keys and logins live; the platform's store by default
    ///     (tests pass `InMemorySecretStore`).
    ///   - configurationFile: The configuration file, reread after a login changes.
    ///   - managementAccess: Who may manage API keys and credentials: over the socket, and
    ///     with remote admin an admin key over HTTPS.
    ///   - auditLogger: Where management calls are logged.
    public init(
        configuration: PostConfiguration,
        secretStore: any SecretStore = SecretStores.default,
        configurationFile: URL = PostConfiguration.defaultFileURL,
        managementAccess: ManagementAccessPolicy = ManagementAccessPolicy(),
        auditLogger: Logger = Logger(label: "com.cocoanetics.Post.Audit")
    ) {
        let credentialStore = CredentialStore(store: secretStore)
        self.connectionManager = IMAPConnectionManager(configuration: configuration, credentialStore: credentialStore)
        self.apiKeyStore = APIKeyStore(store: secretStore)
        self.adminKeyStore = AdminKeyStore(store: secretStore)
        self.credentialStore = credentialStore
        self.configurationFile = configurationFile
        self.managementAccess = managementAccess
        self.auditLogger = auditLogger
        self.httpKeyGate = HTTPKeyGate(auditLogger: auditLogger)
    }

    /// Where the secrets live, for messages such as "stored in the login keychain".
    public nonisolated var secretStoreDisplayName: String { credentialStore.displayName }

    /// The daemon's configuration: `~/.post.json` merged with the logins of the secret
    /// store. Without any configured server it is empty rather than an error, so a fresh
    /// install can start the daemon and then store its first login through it.
    public static func loadDaemonConfiguration(
        from fileURL: URL = PostConfiguration.defaultFileURL,
        secretStore: any SecretStore = SecretStores.default
    ) throws -> PostConfiguration {
        try PostConfiguration.load(
            from: fileURL, credentialStore: CredentialStore(store: secretStore), allowingNoServers: true)
    }

    /// Preloads all API key scopes, and the admin keys, from the secret store into memory.
    /// This is useful at daemon startup to trigger a single keychain authorization prompt,
    /// and to refuse to start when the secret store cannot be read.
    /// - Returns: Number of API keys loaded (admin keys are not API keys)
    public func primeAPIKeyScopes() throws -> Int {
        let records = try apiKeyStore.listKeys()
        let adminKeys = try adminKeyStore.list()
        var serverMapping: [String: Set<String>] = [:]
        var scopeMapping: [String: Set<String>] = [:]
        serverMapping.reserveCapacity(records.count)
        scopeMapping.reserveCapacity(records.count)

        for record in records {
            serverMapping[record.token] = Set(record.allowedServerIDs)
            scopeMapping[record.token] = record.effectiveScopes
        }

        scopedServerIDsByToken = serverMapping
        scopesByToken = scopeMapping
        adminKeysByHash = Dictionary(adminKeys.map { ($0.keySHA256, $0) }, uniquingKeysWith: { first, _ in first })
        httpKeyGate.update(apiKeyTokens: Set(serverMapping.keys), adminKeyHashes: Set(adminKeysByHash.keys))
        apiKeyScopesPrimed = true
        apiKeyRequiredForMCP = !records.isEmpty
        return records.count
    }

    /// The authorization handler of the HTTP transport while it serves remote admin (#82):
    /// a request without a valid API key or admin key is refused before any tool runs, even
    /// while no API key exists, when the other transports need none.
    ///
    /// It is given only the token; `noteRefusedHTTPRequest(_:)` then gets the whole request.
    public nonisolated func authorizeHTTPRequest(token: String?) -> HTTPSSETransport.AuthorizationResult {
        let token = Self.nonEmpty(token)
        if let token, httpKeyGate.admits(token) {
            return .authorized
        }
        return .unauthorized(token == nil ? "An API key or admin key is required." : "Invalid API key or admin key.")
    }

    /// Notes a request the HTTP port answered with 401 while it serves remote admin (#82): in
    /// the audit log, without the tool it asks for, and, if it tried an admin key, as a failed
    /// attempt of its client, which counts with those the management tools refuse.
    public nonisolated func noteRefusedHTTPRequest(_ request: HTTPRouteRequest<Data?>) {
        let token = Self.nonEmpty(request.bearerToken)
        if let token, httpKeyGate.admits(token) {
            // A valid key, but not the one its session was opened with.
            return
        }
        let address = managementAccess.clientAddress(of: RemoteManagementRequest(
            peerAddress: request.peerAddress,
            forwardedProto: request.header("X-Forwarded-Proto"),
            forwardedFor: request.header("X-Forwarded-For")))
        httpKeyGate.logRefusal(of: token, from: address)

        guard let address, let token, token.hasPrefix(AdminKeyStore.keyPrefix) else {
            return
        }
        let now = Date()
        let locksOut = adminAuthenticationLimiter.withLock { limiter in
            limiter.lockedUntil(address, now: now) == nil && limiter.recordFailure(address, now: now) != nil
        }
        if locksOut {
            httpKeyGate.logLockout(of: address)
        }
    }

    /// Starts configured IMAP IDLE watches (dedicated connections via SwiftMail) for servers
    /// that have `idle: true` in ~/.post.json.
    public func shutdown() async {
        stopIdleWatches()
        await connectionManager.shutdown()
    }

    /// Reloads configuration from disk, restarts IDLE watches and connections.
    public func reloadConfiguration() async {
        logger.info("Reloading configuration...")

        do {
            let newConfig = try PostConfiguration.load(
                from: configurationFile, credentialStore: credentialStore, allowingNoServers: true)

            // Stop all IDLE watches
            stopIdleWatches()

            // Shut down existing connections and replace the connection manager
            await replaceConnectionManager(configuration: newConfig)
            do {
                let keyCount = try primeAPIKeyScopes()
                logger.info("API key scopes refreshed (\(keyCount) key(s)).")
            } catch {
                logger.error("Failed to refresh API key scopes: \(error.localizedDescription)")
            }

            logger.info("Configuration reloaded. \(newConfig.servers.count) server(s) configured.")

            // Restart IDLE watches
            await startIdleWatches()
        } catch {
            logger.error("Failed to reload configuration: \(error.localizedDescription)")
        }
    }

    /// Shuts down the current connections and switches to a connection manager for
    /// `configuration`. The per-account locks and extra-connection leases are kept.
    internal func replaceConnectionManager(configuration: PostConfiguration) async {
        await connectionManager.shutdown()
        connectionManager = IMAPConnectionManager(configuration: configuration, credentialStore: credentialStore)
    }

    /// The lock that keeps "select a mailbox, then run commands in it" together on the
    /// account's shared primary connection.
    internal func primaryLock(for serverId: String) -> AsyncSerialLock {
        if let lock = primaryLocks[serverId] {
            return lock
        }
        let lock = AsyncSerialLock()
        primaryLocks[serverId] = lock
        return lock
    }

    /// The leases for the account's extra connections
    /// (`IMAPConnectionManager.extraConnectionsPerServer` slots).
    internal func extraConnectionPool(for serverId: String) -> ConnectionSlotPool {
        if let pool = extraConnectionPools[serverId] {
            return pool
        }
        let pool = ConnectionSlotPool(size: IMAPConnectionManager.extraConnectionsPerServer)
        extraConnectionPools[serverId] = pool
        return pool
    }

    // MARK: - Management (API keys, admin keys and credentials)
    //
    // Accepted over the daemon's Unix socket from the daemon's own user, root or the
    // configured adminGroup, and with remoteAdmin from an admin key over HTTPS through a
    // trusted proxy (see ManagementAccessPolicy); never over TCP, whatever API key is sent.
    // Each tool makes the one check, authorizeManagement, which also writes the audit log.
    // The implementations are in PostServer+Management.swift.

    /// Creates a scoped API key and returns it; the token is shown only here. The key works on the
    /// very next request. Management tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter servers: Server IDs the key may use
    /// - Parameter scopes: What the key may do: imap, smtp (default: imap)
    @MCPTool
    public func createAPIKey(servers: [String], scopes: [String]? = nil) async throws -> APIKeyInfo {
        try await authorizeManagement(ManagementAction(
            "createAPIKey", "servers \(Self.auditList(servers)), scopes \(Self.auditList(scopes ?? ["imap"]))"))
        return try createAPIKeyNow(servers: servers, scopes: scopes)
    }

    /// Lists the scoped API keys, newest first, each with its ID. The tokens are included over the
    /// daemon's Unix socket, never for a remote admin. Management tool: over the daemon's Unix
    /// socket, or for an admin key over HTTPS.
    @MCPTool
    public func listAPIKeys() async throws -> [APIKeyInfo] {
        let grant = try await authorizeManagement(ManagementAction("listAPIKeys"))
        return try listAPIKeysNow(grant: grant)
    }

    /// Deletes a scoped API key, given by its token or its ID; it is refused from the very next
    /// request on. Management tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter token: The API key (UUID)
    /// - Parameter id: The key's ID (key-…), as listAPIKeys reports it
    @MCPTool
    public func deleteAPIKey(token: String? = nil, id: String? = nil) async throws -> String {
        // Read once, for the log and the deletion: MCP clients send an argument they leave out
        // as an empty string, and that is no token.
        let token = Self.nonEmpty(token)
        let id = Self.nonEmpty(id)
        let named = token.map(APIKeyStore.keyID(forToken:)) ?? KeyDigest.id(in: id, prefix: APIKeyStore.idPrefix)
        try await authorizeManagement(ManagementAction("deleteAPIKey", "key \(named ?? "(no ID)")"))
        return try deleteAPIKeyNow(token: token, id: id)
    }

    /// Creates an admin key, the credential for managing API keys and credentials over HTTPS with
    /// remoteAdmin, and returns it; the key is shown only here, the daemon keeps its hash. Management
    /// tool: only over the daemon's Unix socket.
    /// - Parameter label: What the key is for, e.g. the machine it is used from
    @MCPTool
    public func createAdminKey(label: String? = nil) async throws -> NewAdminKey {
        try await authorizeManagement(ManagementAction("createAdminKey", "label \(Self.auditValue(label))", socketOnly: true))
        return try createAdminKeyNow(label: label)
    }

    /// Lists the admin keys, newest first, without the keys themselves. Management tool: only over the
    /// daemon's Unix socket.
    @MCPTool
    public func listAdminKeys() async throws -> [AdminKeyInfo] {
        try await authorizeManagement(ManagementAction("listAdminKeys", socketOnly: true))
        return try adminKeyStore.list().map(AdminKeyInfo.init)
    }

    /// Deletes an admin key; it is refused from the very next request on. Management tool: only over
    /// the daemon's Unix socket.
    /// - Parameter id: The key's ID (admin-…)
    @MCPTool
    public func deleteAdminKey(id: String) async throws -> String {
        let named = KeyDigest.id(in: id, prefix: AdminKeyStore.accountPrefix)
        try await authorizeManagement(ManagementAction("deleteAdminKey", "key \(named ?? "(no ID)")", socketOnly: true))
        return try deleteAdminKeyNow(id: id)
    }

    /// What is already known for a server's IMAP or SMTP login (host, port, username, security, and
    /// whether the daemon would fill in the password from ~/.post.json, as it does only for its own
    /// user and root), so a client asks only for the rest. Returns no secret. Management tool: over
    /// the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter server: Server ID
    /// - Parameter credentialProtocol: Which login: imap or smtp
    @MCPTool
    public func credentialDefaults(server: String, credentialProtocol: CredentialProtocol = .imap) async throws -> CredentialDefaults {
        let grant = try await authorizeManagement(ManagementAction(
            "credentialDefaults", "server \(Self.auditValue(server)), \(credentialProtocol.rawValue)"))
        return try credentialDefaultsNow(server: server, credentialProtocol: credentialProtocol, grant: grant)
    }

    /// Stores a server's IMAP or SMTP password login in the daemon's secret store, replacing the
    /// previous one; the next connection uses it. Missing values come from ~/.post.json and, for
    /// SMTP, the stored IMAP login; the password only for the daemon's own user and root.
    /// Management tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter server: Server ID
    /// - Parameter credentialProtocol: Which login: imap or smtp
    /// - Parameter host: IMAP or SMTP host
    /// - Parameter port: Port (default 993 for imap, 465 for smtp)
    /// - Parameter username: Login name
    /// - Parameter password: Password; the daemon's own user and root may omit it when ~/.post.json has one
    /// - Parameter security: tls or starttls (default: from the port)
    @MCPTool
    public func setCredential(
        server: String,
        credentialProtocol: CredentialProtocol = .imap,
        host: String? = nil,
        port: Int? = nil,
        username: String? = nil,
        password: String? = nil,
        security: String? = nil
    ) async throws -> CredentialInfo {
        let grant = try await authorizeManagement(ManagementAction(
            "setCredential",
            "server \(Self.auditValue(server)), \(credentialProtocol.rawValue), host \(Self.auditValue(host)), "
                + "username \(Self.auditValue(username))"))
        return try await setCredentialNow(
            server: server, credentialProtocol: credentialProtocol, host: host, port: port,
            username: username, password: password, security: security, grant: grant)
    }

    /// Stores an OAuth 2.0 (XOAUTH2) authorization as a server's IMAP login, replacing the previous
    /// login; the next connection uses it. The client runs the browser flow and sends only the
    /// result. Management tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter server: Server ID
    /// - Parameter host: IMAP host
    /// - Parameter port: IMAP port
    /// - Parameter email: Mailbox address, the XOAUTH2 user
    /// - Parameter clientID: OAuth client ID
    /// - Parameter clientSecret: OAuth client secret, if the provider requires one
    /// - Parameter accessToken: Current access token
    /// - Parameter refreshToken: Refresh token
    /// - Parameter expiresAt: When the access token expires
    /// - Parameter tokenEndpoint: The provider's token endpoint (https)
    /// - Parameter smtpHost: SMTP host used for sending with this authorization
    /// - Parameter smtpPort: SMTP port used for sending with this authorization
    @MCPTool
    public func storeOAuthCredential(
        server: String,
        host: String,
        port: Int,
        email: String,
        clientID: String,
        clientSecret: String? = nil,
        accessToken: String? = nil,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        tokenEndpoint: URL,
        smtpHost: String? = nil,
        smtpPort: Int? = nil
    ) async throws -> CredentialInfo {
        try await authorizeManagement(ManagementAction(
            "storeOAuthCredential",
            "server \(Self.auditValue(server)), host \(Self.auditValue(host)), email \(Self.auditValue(email))"))
        let credentials = OAuthCredentials(
            email: email, clientID: clientID, clientSecret: clientSecret, accessToken: accessToken,
            refreshToken: refreshToken, expiresAt: expiresAt, tokenEndpoint: tokenEndpoint,
            smtpHost: smtpHost, smtpPort: smtpPort)
        return try await storeOAuthCredentialNow(server: server, host: host, port: port, credentials: credentials)
    }

    /// Deletes a server's stored IMAP or SMTP login; open connections of the server are closed.
    /// Management tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter server: Server ID
    /// - Parameter credentialProtocol: Which login: imap or smtp
    @MCPTool
    public func deleteCredential(server: String, credentialProtocol: CredentialProtocol = .imap) async throws -> String {
        try await authorizeManagement(ManagementAction(
            "deleteCredential", "server \(Self.auditValue(server)), \(credentialProtocol.rawValue)"))
        return try await deleteCredentialNow(server: server, credentialProtocol: credentialProtocol)
    }

    /// Lists the IMAP and SMTP logins without passwords or tokens: those in the secret store, and
    /// those with a plain-text password still in ~/.post.json (marked fromConfigFile). Management
    /// tool: over the daemon's Unix socket, or for an admin key over HTTPS.
    /// - Parameter credentialProtocol: Only this kind: imap or smtp (default: both)
    @MCPTool
    public func listCredentials(credentialProtocol: CredentialProtocol? = nil) async throws -> [CredentialInfo] {
        try await authorizeManagement(ManagementAction("listCredentials", credentialProtocol?.rawValue ?? ""))
        return try listCredentialsNow(credentialProtocol: credentialProtocol)
    }

    /// Moves the plain-text IMAP and SMTP passwords of ~/.post.json into the secret store. Each
    /// login is stored and read back; only then are the `password` fields removed from the file,
    /// whose previous contents go to ~/.post.json.bak. A server whose stored login has a different
    /// host or username is reported as a conflict and left untouched. Returns a report per server,
    /// without passwords. Management tool: only over the daemon's Unix socket.
    /// - Parameter server: Only this server ID (default: every server with a password in the file)
    /// - Parameter keepConfig: Copy into the store but leave ~/.post.json unchanged, for a file shared between machines
    @MCPTool
    public func importCredentials(server: String? = nil, keepConfig: Bool = false) async throws -> CredentialImportReport {
        try await authorizeManagement(ManagementAction(
            "importCredentials", "server \(Self.auditValue(server)), keepConfig \(keepConfig)", socketOnly: true))
        return try await importCredentialsNow(server: server, keepConfig: keepConfig)
    }

    /// Lists all configured IMAP servers with their connection details
    @MCPTool
    public func listServers() async throws -> [ServerInfo] {
        let infos = await connectionManager.serverInfos()
        guard let allowed = try await allowedServerIDsForCurrentSession() else {
            return infos
        }
        return infos.filter { allowed.contains($0.id) }
    }

    /// Lists emails in a mailbox on the specified server
    /// - Parameter serverId: The server identifier from config
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    /// - Parameter limit: Number of messages to list (default: 10)
    @MCPTool
    public func listMessages(serverId: String, mailbox: String = "INBOX", limit: Int = 10) async throws -> [MessageHeader] {
        guard limit > 0 else {
            throw PostServerError.invalidLimit(limit)
        }

        return try await withExtraConnection(serverId: serverId) { connection in
            let status = try await connection.selectMailbox(mailbox)
            guard let latest = status.latest(limit) else {
                return []
            }

            // Header data only; the listing shows nothing from the bodies.
            let headers = try await fetchHeaders(for: latest.toArray(), using: connection)
            return headers.sorted { $0.uid > $1.uid }
        }
    }

    /// Fetches one or more emails by UID set.
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: UID(s) to fetch, comma-separated, ranges allowed e.g. 1,3,5-10
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func fetchMessage(serverId: String, uids: String, mailbox: String = "INBOX") async throws -> [MessageDetail] {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            var messages: [MessageDetail] = []

            // One FETCH with the set as given: a range like 1-1000000 stays compact, and the
            // server answers only for the messages that exist.
            for info in try await server.fetchHeaderInfos(using: set) {
                guard let uid = info.uid else { continue }
                // Download the text and HTML bodies only; attachments are listed by name and type.
                let outline = Message(header: info, parts: try await server.fetchStructure(uid))
                let message = try await downloading(outline.bodies, of: outline, uid: uid, using: server)
                let additionalHeaders = await fetchAdditionalHeaders(for: message, using: server)

                messages.append(messageDetail(from: message, additionalHeaders: additionalHeaders))
            }

            return messages.sorted { $0.uid < $1.uid }
        }
    }

    /// Fetches raw RFC 822 message data for one or more UIDs.
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: UID(s) to fetch, comma-separated, ranges allowed e.g. 1,3,5-10
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func fetchRawMessages(serverId: String, uids: String, mailbox: String = "INBOX") async throws -> [RawMessage] {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withExtraConnection(serverId: serverId) { connection in
            _ = try await connection.selectMailbox(mailbox)
            var results: [RawMessage] = []

            for uid in set.toArray() {
                let data = try await connection.fetchRawMessage(identifier: uid, timeoutSeconds: nil)
                results.append(RawMessage(uid: Int(uid.value), rawData: data))
            }

            return results.sorted { $0.uid < $1.uid }
        }
    }

    /// Lists mailbox folders on the specified server
    /// - Parameter serverId: The server identifier
    @MCPTool
    public func listFolders(serverId: String) async throws -> [MailboxInfo] {
        try await withServer(serverId: serverId) { server in
            let folders = try await server.listMailboxes()

            return folders
                .map {
                    MailboxInfo(
                        name: $0.name,
                        specialUse: specialUseDescription(for: $0.attributes)
                    )
                }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    /// Creates a mailbox folder on the specified server
    /// - Parameter serverId: The server identifier
    /// - Parameter name: Mailbox name to create
    @MCPTool
    public func createMailbox(serverId: String, name: String) async throws -> String {
        try await withServer(serverId: serverId) { server in
            try await server.createMailbox(name)
            return "Created mailbox '\(name)'."
        }
    }

    /// Gets mailbox status information without selecting the mailbox
    /// - Parameter serverId: The server identifier
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func mailboxStatus(serverId: String, mailbox: String = "INBOX") async throws -> Mailbox.Status {
        try await withServer(serverId: serverId) { server in
            try await server.mailboxStatus(mailbox)
        }
    }

    /// Searches emails on the specified server
    /// - Parameter serverId: The server identifier
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    /// - Parameter from: Search in From field
    /// - Parameter subject: Search in Subject field
    /// - Parameter text: Full-text search
    /// - Parameter since: Messages since date (ISO 8601)
    /// - Parameter before: Messages before date (ISO 8601)
    /// - Parameter flagged: Only flagged messages when true
    /// - Parameter unflagged: Only unflagged messages when true
    @MCPTool
    public func searchMessages(
        serverId: String,
        mailbox: String = "INBOX",
        from fromAddress: String? = nil,
        subject: String? = nil,
        text: String? = nil,
        since: String? = nil,
        before: String? = nil,
        headerField: String? = nil,
        headerValue: String? = nil,
        unseen: Bool? = nil,
        seen: Bool? = nil,
        flagged: Bool? = nil,
        unflagged: Bool? = nil,
        limit: Int = 100,
        afterUid: Int? = nil
    ) async throws -> SearchResult {
        try await withExtraConnection(serverId: serverId) { connection in
            _ = try await connection.selectMailbox(mailbox)

            var criteria: [SearchCriteria] = []

            if let fromAddress, !fromAddress.isEmpty {
                criteria.append(.from(fromAddress))
            }

            if let subject, !subject.isEmpty {
                criteria.append(.subject(subject))
            }

            if let text, !text.isEmpty {
                criteria.append(.text(text))
            }

            if let since, !since.isEmpty {
                criteria.append(.since(try parseISO8601Date(since, field: "since")))
            }

            if let before, !before.isEmpty {
                criteria.append(.before(try parseISO8601Date(before, field: "before")))
            }

            if let headerField, !headerField.isEmpty, let headerValue, !headerValue.isEmpty {
                criteria.append(.header(headerField, headerValue))
            }

            if unseen == true {
                criteria.append(.unseen)
            }
            if seen == true {
                criteria.append(.seen)
            }
            if flagged == true {
                criteria.append(.flagged)
            }
            if unflagged == true {
                criteria.append(.unflagged)
            }

            if criteria.isEmpty {
                criteria.append(.all)
            }

            // Build UID range for cursor-based pagination
            var identifierSet: MessageIdentifierSet<UID>?
            if let afterUid {
                // Validate cursor bounds (IMAP UID max is UInt32.max)
                guard afterUid >= 0, afterUid < Int(UInt32.max) else {
                    throw IMAPError.invalidArgument("afterUid \(afterUid) exceeds IMAP UID bounds (0..\(UInt32.max))")
                }
                // Only search UIDs greater than the cursor
                identifierSet = MessageIdentifierSet(UID(UInt32(afterUid + 1))...)
            }

            // Use extended search with PARTIAL for server-side paging.
            // RFC 9394 window is 1-based relative to the current scoped search result set.
            let result = try await connection.searchUIDs(
                identifierSet: identifierSet,
                criteria: criteria,
                partialRange: makeFirstPartialRange(limit: limit)
            )

            let limitedUIDs: [UID]
            if let partial = result.partial {
                limitedUIDs = partial.results.toArray()
            } else if let uidSet = result.all {
                // Fallback for servers that ignore PARTIAL / lack ESEARCH support.
                limitedUIDs = Array(uidSet.toArray().prefix(limit))
            } else {
                limitedUIDs = []
            }

            // Extract metadata
            let totalCount = result.count
            
            // Get the limited UIDs
            guard !limitedUIDs.isEmpty else {
                // No results
                return SearchResult(
                    total: totalCount,
                    messages: [],
                    page: SearchResultPage(returned: 0, hasMore: false, next: nil)
                )
            }

            // Fetch only the headers for the limited UIDs, not the full messages
            let headers = try await fetchHeaders(for: limitedUIDs, using: connection)
            let sortedHeaders = headers.sorted { $0.uid > $1.uid }
            
            // Calculate returned range
            let returnedUIDs = sortedHeaders.map(\.uid)
            let returnedMax = returnedUIDs.max()
            
            // Check if there are more results and prepare next cursor
            let hasMore = limitedUIDs.count == limit
            let next = hasMore && returnedMax != nil ? SearchResultNext(afterUid: returnedMax!) : nil

            return SearchResult(
                total: totalCount,
                messages: sortedHeaders,
                page: SearchResultPage(
                    returned: sortedHeaders.count,
                    hasMore: hasMore,
                    next: next
                )
            )
        }
    }

    /// Moves messages to another folder
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter targetMailbox: Target folder
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func moveMessages(serverId: String, uids: String, targetMailbox: String, mailbox: String = "INBOX") async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            try await server.move(messages: set, to: targetMailbox)
            return "Moved \(set.count) message(s) from \(mailbox) to \(targetMailbox)."
        }
    }

    /// Copies messages to another folder
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter targetMailbox: Target folder
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func copyMessages(serverId: String, uids: String, targetMailbox: String, mailbox: String = "INBOX") async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            try await server.copy(messages: set, to: targetMailbox)
            return "Copied \(set.count) message(s) from \(mailbox) to \(targetMailbox)."
        }
    }

    /// Adds or removes flags on messages
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter flags: Comma-separated flag names
    /// - Parameter operation: "add" or "remove"
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func flagMessages(
        serverId: String,
        uids: String,
        flags: String,
        operation: String,
        mailbox: String = "INBOX"
    ) async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        let parsedFlags = try parseFlags(flags)
        let operationValue = operation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let flagLabel = parsedFlags.map(\.description).joined(separator: ", ")

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)

            switch operationValue {
            case "add":
                try await server.store(flags: parsedFlags, on: set, operation: .add)
                return "Added flags [\(flagLabel)] on \(set.count) message(s)."
            case "remove":
                try await server.store(flags: parsedFlags, on: set, operation: .remove)
                return "Removed flags [\(flagLabel)] on \(set.count) message(s)."
            default:
                throw PostServerError.invalidFlagOperation(operation)
            }
        }
    }

    /// Moves messages to the trash folder
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func trashMessages(serverId: String, uids: String, mailbox: String = "INBOX") async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.listSpecialUseMailboxes()
            _ = try await server.selectMailbox(mailbox)
            try await server.moveToTrash(messages: set)
            return "Trashed \(set.count) message(s)."
        }
    }

    /// Archives messages (marks as read, moves to archive folder)
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func archiveMessages(serverId: String, uids: String, mailbox: String = "INBOX") async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.listSpecialUseMailboxes()
            _ = try await server.selectMailbox(mailbox)
            try await server.archive(messages: set)
            return "Archived \(set.count) message(s)."
        }
    }

    /// Marks messages as junk and moves to junk folder
    /// - Parameter serverId: The server identifier
    /// - Parameter uids: Comma-separated UIDs
    /// - Parameter mailbox: Source mailbox (default: "INBOX")
    @MCPTool
    public func junkMessages(serverId: String, uids: String, mailbox: String = "INBOX") async throws -> String {
        guard let set = MessageIdentifierSet<UID>(string: uids) else {
            throw PostServerError.invalidUIDSet(uids)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.listSpecialUseMailboxes()
            _ = try await server.selectMailbox(mailbox)
            try await server.markAsJunk(messages: set)
            return "Marked \(set.count) message(s) as junk."
        }
    }

    /// Permanently removes deleted messages from a mailbox
    /// - Parameter serverId: The server identifier
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func expungeMessages(serverId: String, mailbox: String = "INBOX") async throws -> String {
        try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            try await server.expunge()
            return "Expunged deleted messages from \(mailbox)."
        }
    }

    /// Gets quota information for the mailbox quota root
    /// - Parameter serverId: The server identifier
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func getQuota(serverId: String, mailbox: String = "INBOX") async throws -> Quota {
        try await withServer(serverId: serverId) { server in
            try await server.getQuotaRoot(mailboxName: mailbox)
        }
    }

    /// Lists IMAP namespaces for a server (personal, other users, shared).
    /// Useful for discovering mailbox hierarchies and path separators.
    /// - Parameter serverId: The server identifier
    @MCPTool
    public func listNamespaces(serverId: String) async throws -> NamespaceInfo {
        try await withServer(serverId: serverId) { server in
            let response = try await server.fetchNamespaces()
            let personal = response.personal.map { NamespaceEntry(prefix: $0.prefix, delimiter: $0.delimiter.map(String.init)) }
            let otherUsers = response.otherUsers.map { NamespaceEntry(prefix: $0.prefix, delimiter: $0.delimiter.map(String.init)) }
            let shared = response.shared.map { NamespaceEntry(prefix: $0.prefix, delimiter: $0.delimiter.map(String.init)) }
            return NamespaceInfo(personal: personal, otherUsers: otherUsers, shared: shared)
        }
    }

    /// Counts messages matching search criteria using ESEARCH (efficient server-side count).
    /// Returns count, min UID, and max UID without transferring all matching UIDs.
    /// - Parameter serverId: The server identifier
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    /// - Parameter from: Search in From field
    /// - Parameter subject: Search in Subject field
    /// - Parameter text: Full-text search
    /// - Parameter since: Messages since date (ISO 8601)
    /// - Parameter before: Messages before date (ISO 8601)
    /// - Parameter unseen: Only unseen messages when true
    /// - Parameter seen: Only seen messages when true
    /// - Parameter flagged: Only flagged messages when true
    @MCPTool
    public func countMessages(
        serverId: String,
        mailbox: String = "INBOX",
        from fromAddress: String? = nil,
        subject: String? = nil,
        text: String? = nil,
        since: String? = nil,
        before: String? = nil,
        unseen: Bool? = nil,
        seen: Bool? = nil,
        flagged: Bool? = nil
    ) async throws -> SearchCount {
        try await withExtraConnection(serverId: serverId) { connection in
            _ = try await connection.selectMailbox(mailbox)

            var criteria: [SearchCriteria] = []
            if let fromAddress, !fromAddress.isEmpty { criteria.append(.from(fromAddress)) }
            if let subject, !subject.isEmpty { criteria.append(.subject(subject)) }
            if let text, !text.isEmpty { criteria.append(.text(text)) }
            if let since, !since.isEmpty { criteria.append(.since(try parseISO8601Date(since, field: "since"))) }
            if let before, !before.isEmpty { criteria.append(.before(try parseISO8601Date(before, field: "before"))) }
            if unseen == true { criteria.append(.unseen) }
            if seen == true { criteria.append(.seen) }
            if flagged == true { criteria.append(.flagged) }
            if criteria.isEmpty { criteria.append(.all) }

            // COUNT, MIN and MAX only: the full UID list of a large mailbox is one reply
            // line longer than swift-nio-imap's 8 KiB limit.
            let result: ExtendedSearchResult<UID> = try await connection.searchCount(
                identifierSet: nil,
                criteria: criteria,
                calendar: Calendar(identifier: .gregorian)
            )
            return SearchCount(
                count: result.count,
                minUID: result.min.map { Int($0.value) },
                maxUID: result.max.map { Int($0.value) },
                all: result.all.map { $0.toArray().map { Int($0.value) } }
            )
        }
    }

    /// Downloads an attachment from a message
    /// - Parameter serverId: The server identifier
    /// - Parameter uid: The message UID
    /// - Parameter filename: Attachment filename to download (optional, downloads first if omitted)
    /// - Parameter cid: Content-ID of an inline attachment to download
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    /// - Returns: Base64-encoded attachment data with metadata
    @MCPTool
    public func downloadAttachment(serverId: String, uid: Int, filename: String? = nil, cid: String? = nil, mailbox: String = "INBOX") async throws -> AttachmentData {
        guard (1...Int(UInt32.max)).contains(uid) else {
            throw PostServerError.invalidUID(uid)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            let messageUID = UID(UInt32(uid))

            // Choose the part from the message's structure, then download only that part.
            guard let message = try await fetchOutline(uid: messageUID, using: server) else {
                throw PostServerError.messageNotFound(uid: uid, mailbox: mailbox)
            }

            var part: MessagePart
            if let cid {
                let normalizedCID = Self.normalizedContentID(cid)
                guard let match = message.cids.first(where: { part in
                    guard let contentId = part.contentId else { return false }
                    return Self.normalizedContentID(contentId) == normalizedCID
                }) else {
                    throw PostServerError.attachmentContentIdNotFound(contentId: cid, uid: uid)
                }
                part = match
            } else {
                let attachments = message.attachments

                guard !attachments.isEmpty else {
                    throw PostServerError.noAttachments(uid: uid)
                }

                if let filename {
                    guard let match = attachments.first(where: {
                        ($0.filename ?? $0.suggestedFilename).lowercased() == filename.lowercased()
                    }) else {
                        throw PostServerError.attachmentNotFound(filename: filename, uid: uid)
                    }
                    part = match
                } else {
                    part = attachments[0]
                }
            }

            part.data = try await server.fetchPart(section: part.section, of: messageUID)

            guard let data = part.decodedData() ?? part.data else {
                throw PostServerError.attachmentDataMissing(filename: part.suggestedFilename)
            }

            return AttachmentData(
                filename: part.filename.flatMap { $0.isEmpty ? nil : $0 } ?? part.suggestedFilename,
                contentType: part.contentType,
                data: data.base64EncodedString(),
                size: data.count
            )
        }
    }

    /// The image parts of `message` that its HTML body refers to by one of
    /// `contentIDs` (normalized), first part per Content-ID. A part whose declared
    /// size is over the limit for embedding is left out, so it is not downloaded.
    internal nonisolated static func inlineImageParts(
        of message: Message, referencedBy contentIDs: Set<String>
    ) -> [MessagePart] {
        var seen: Set<String> = []
        return message.cids.filter { part in
            guard let contentID = part.contentId.map(normalizedContentID),
                  contentIDs.contains(contentID),
                  HTMLToPDF.inlineImageMediaType(part.contentType) != nil,
                  (part.size ?? 0) <= maximumEncodedInlineImageBytes(encoding: part.encoding)
            else { return false }
            return seen.insert(contentID).inserted
        }
    }

    /// The largest declared (still transfer-encoded) size of an image part whose
    /// decoded data can fit `HTMLToPDF.maximumInlineImageBytes`. The declared size
    /// counts the line breaks the encoding adds: base64 folds every 76 characters,
    /// quoted-printable every 76 with a soft `=` break.
    internal nonisolated static func maximumEncodedInlineImageBytes(encoding: String?) -> Int {
        let decoded = HTMLToPDF.maximumInlineImageBytes
        let slack = 1024
        switch encoding?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64":
            let encoded = (decoded + 2) / 3 * 4
            return encoded + (encoded + 75) / 76 * 2 + slack
        case "quoted-printable":
            let encoded = decoded * 3
            return encoded + (encoded + 74) / 75 * 3 + slack
        default:
            return decoded + slack
        }
    }

    /// The downloaded parts among `inlineImageParts`, by normalized Content-ID,
    /// as `HTMLToPDF.render` takes them.
    internal nonisolated static func inlineImages(
        of message: Message, referencedBy contentIDs: Set<String>
    ) -> [String: HTMLToPDF.InlineImage] {
        var images: [String: HTMLToPDF.InlineImage] = [:]
        for part in inlineImageParts(of: message, referencedBy: contentIDs) {
            guard let contentID = part.contentId, let data = part.decodedData() ?? part.data,
                  data.count <= HTMLToPDF.maximumInlineImageBytes else { continue }
            images[normalizedContentID(contentID)] =
                HTMLToPDF.InlineImage(contentType: part.contentType, data: data)
        }
        return images
    }

    internal nonisolated static func normalizedContentID(_ contentID: String) -> String {
        var value = contentID.trimmingCharacters(in: .whitespacesAndNewlines)

        if value.lowercased().hasPrefix("cid:") {
            value = String(value.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if value.hasPrefix("<"), value.hasSuffix(">"), value.count >= 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return (value.removingPercentEncoding ?? value).lowercased()
    }

    /// Downloads the raw RFC 822 source of a single message as binary data.
    /// - Parameter serverId: The server identifier
    /// - Parameter uid: The message UID
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    @MCPTool
    public func downloadEml(serverId: String, uid: Int, mailbox: String = "INBOX") async throws -> Data {
        guard (1...Int(UInt32.max)).contains(uid) else {
            throw PostServerError.invalidUID(uid)
        }
        return try await withExtraConnection(serverId: serverId) { connection in
            _ = try await connection.selectMailbox(mailbox)
            let uid = UID(UInt32(uid))
            return try await connection.fetchRawMessage(identifier: uid, timeoutSeconds: nil)
        }
    }

    /// Exports a message body as PDF data (base64-encoded).
    /// Uses HTML body if available, otherwise converts text body from Markdown to HTML first.
    /// - Parameter serverId: The server identifier
    /// - Parameter uid: The message UID
    /// - Parameter mailbox: Mailbox name (default: "INBOX")
    /// - Returns: Base64-encoded PDF data
    @MCPTool
    public func exportPDF(serverId: String, uid: Int, mailbox: String = "INBOX") async throws -> AttachmentData {
        guard (1...Int(UInt32.max)).contains(uid) else {
            throw PostServerError.invalidUID(uid)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.selectMailbox(mailbox)
            let messageUID = UID(UInt32(uid))

            guard let outline = try await fetchOutline(uid: messageUID, using: server) else {
                throw PostServerError.messageNotFound(uid: uid, mailbox: mailbox)
            }
            // The PDF is rendered from the text or HTML body; attachments are not downloaded.
            var message = try await downloading(outline.bodies, of: outline, uid: messageUID, using: server)

            // Except the images the HTML body shows from the message itself (`cid:`).
            let referencedContentIDs = HTMLToPDF.inlineImageContentIDs(in: message.htmlBody ?? "")
            let inlineImageParts = Self.inlineImageParts(of: message, referencedBy: referencedContentIDs)
            if !inlineImageParts.isEmpty {
                // `message` keeps the bodies already downloaded; only the image sections are fetched.
                message = try await downloading(inlineImageParts, of: message, uid: messageUID, using: server)
            }
            let inlineImages = Self.inlineImages(of: message, referencedBy: referencedContentIDs)

            let html: String
            if let htmlBody = message.htmlBody, !htmlBody.isEmpty {
                html = htmlBody
            } else if let textBody = message.textBody, !textBody.isEmpty {
                html = MarkdownToHTML.convert(textBody)
            } else {
                throw PostServerError.emptyBody(uid: uid)
            }

            let subject = message.subject ?? "message-\(uid)"
            let filename = Self.sanitizeFilename(subject) + ".pdf"

            let pdfData = try await HTMLToPDF.render(html: html, inlineImages: inlineImages, logger: logger)
            return AttachmentData(
                filename: filename,
                contentType: "application/pdf",
                data: pdfData.base64EncodedString(),
                size: pdfData.count
            )
        }
    }

    /// Body format for composing emails.
    public enum BodyFormat: String, Sendable, CaseIterable {
        case text
        case html
        case markdown
    }

    /// Creates a new email draft and appends it to the Drafts mailbox.
    /// - Parameter serverId: The server identifier
    /// - Parameter from: Sender address, as `addr@example.com` or `Name <addr@example.com>`
    /// - Parameter to: Comma-separated recipient addresses (`Name <addr@example.com>` accepted; a quoted name may contain a comma)
    /// - Parameter subject: Email subject
    /// - Parameter body: The body content
    /// - Parameter format: Body format: text (default), html, or markdown
    /// - Parameter cc: Optional comma-separated CC addresses (same syntax as `to`)
    /// - Parameter bcc: Optional comma-separated BCC addresses (same syntax as `to`)
    /// - Parameter attachments: Optional comma-separated daemon-host file paths or globs, including inline Markdown files. Use absolute paths readable by the daemon in its sandbox; relative paths/globs and an unexpanded ~ use its working directory/home. Requires the Unix socket as daemon owner or root; TCP/Bonjour and HTTP/HTTPS refuse paths regardless of API/admin key. Admin-group membership alone is insufficient.
    /// - Parameter mailbox: Optional custom mailbox (defaults to server's Drafts folder)
    @MCPTool
    public func createDraft(
        serverId: String,
        from: String,
        to: String,
        subject: String,
        body: String,
        format: BodyFormat = .text,
        cc: String? = nil,
        bcc: String? = nil,
        attachments: String? = nil,
        mailbox: String? = nil,
        inReplyTo: String? = nil,
        references: String? = nil
    ) async throws -> DraftResult {
        if let attachments, !attachments.isEmpty {
            // Only Unix-socket sessions carry kernel peer credentials. Never use
            // lastSocketCaller or the remote-management/admin-key admission path.
            try Self.authorizeAttachmentPaths(peer: await Session.current?.peerCredentials, policy: managementAccess)
        }
        try await assertScopeAllowed("imap")
        try await assertServerAccessAllowed(serverId)

        let sender = try Self.parseAddress(from)
        let recipients = try Self.parseAddressList(to)
        let ccRecipients = try cc.map(Self.parseAddressList) ?? []
        let bccRecipients = try bcc.map(Self.parseAddressList) ?? []

        var resolvedBody = body
        var emailAttachments: [Attachment]?
        if let attachments, !attachments.isEmpty {
            let resolvedPaths = try attachments
                .split(separator: ",")
                .flatMap { segment -> [String] in
                    let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                    attachmentFileAccess?("expand")
                    let expanded = NSString(string: trimmed).expandingTildeInPath
                    if expanded.contains("*") || expanded.contains("?") || expanded.contains("[") {
                        let matches = Self.expandGlob(expanded)
                        guard !matches.isEmpty else {
                            throw PostServerError.noGlobMatches(expanded)
                        }
                        return matches
                    }
                    return [expanded]
                }

            let urls = try resolvedPaths.map { path in
                let url = URL(fileURLWithPath: path)
                attachmentFileAccess?("probe")
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw PostServerError.fileNotFound(url.path)
                }
                return url
            }
            let prepared = try Self.prepareAttachments(
                from: urls,
                resolvingReferencesIn: body,
                format: format,
                fileAccess: attachmentFileAccess
            )
            resolvedBody = prepared.body
            emailAttachments = prepared.attachments
        }

        let textBody: String
        let htmlBody: String?

        switch format {
        case .html:
            htmlBody = resolvedBody
            let converter = HTMLToMarkdown(data: Data(resolvedBody.utf8))
            textBody = try await converter.markdown()
        case .markdown:
            htmlBody = MarkdownToHTML.document(resolvedBody, stylesheet: Self.emailStylesheet)
            textBody = resolvedBody
        case .text:
            textBody = resolvedBody
            let plainHTML = Self.plainTextToHTML(resolvedBody)
            htmlBody = Self.wrapHTMLDocument(plainHTML)
        }

        var additionalHeaders: [String: String]?
        if let inReplyTo {
            additionalHeaders = (additionalHeaders ?? [:])
            additionalHeaders?["In-Reply-To"] = inReplyTo
        }
        if let references {
            additionalHeaders = (additionalHeaders ?? [:])
            additionalHeaders?["References"] = references
        }

        var email = Email(
            sender: sender,
            recipients: recipients,
            ccRecipients: ccRecipients,
            bccRecipients: bccRecipients,
            subject: subject,
            textBody: textBody,
            htmlBody: htmlBody,
            attachments: emailAttachments
        )
        email.additionalHeaders = additionalHeaders

        if let draftWriter {
            return try await draftWriter(email, mailbox)
        }

        return try await withServer(serverId: serverId) { server in
            _ = try await server.listSpecialUseMailboxes()
            
            // Determine target mailbox and validate Drafts exists if needed
            let targetMailbox: String
            if let mailbox {
                targetMailbox = mailbox
            } else {
                // Validate that a Drafts folder exists (checks both \Drafts flag and common names)
                do {
                    let draftsMailbox = try await server.draftsFolder
                    targetMailbox = draftsMailbox.name
                } catch {
                    throw PostServerError.noDraftsFolder(serverId: serverId)
                }
            }
            
            let result = try await server.createDraft(from: email, in: mailbox)
            let uid = result.firstUID.map { Int($0.value) }
            return DraftResult(mailbox: targetMailbox, uid: uid)
        }
    }

    /// Parses a single RFC 5322 mailbox, such as `Jane Doe <jane@example.com>`.
    static func parseAddress(_ value: String) throws -> EmailAddress {
        guard let address = EmailAddress(value) else {
            throw PostServerError.invalidAddress(value)
        }
        return address
    }

    /// Parses a comma-separated address list such as a `To`/`Cc`/`Bcc` value,
    /// respecting quoted display names that may themselves contain a comma.
    static func parseAddressList(_ value: String) throws -> [EmailAddress] {
        var mailboxes: [EmailAddress] = []
        for entry in AddressParser.parseAddressList(value) {
            switch entry {
            case .mailbox(let address):
                mailboxes.append(address)
            case .group(_, let members):
                mailboxes.append(contentsOf: members)
            case .invalid(let text):
                throw PostServerError.invalidAddress(text)
            }
        }
        return mailboxes
    }

    /// Marks files referenced by `attachment:<filename>` in Markdown as inline
    /// and rewrites those references to the generated Content-ID.
    static func prepareAttachments(
        from urls: [URL],
        resolvingReferencesIn body: String,
        format: BodyFormat,
        fileAccess: (@Sendable (String) -> Void)? = nil
    ) throws -> (body: String, attachments: [Attachment]) {
        let references = format == .markdown
            ? markdownAttachmentReferences(in: body)
            : []
        let referencedTargets = Set(references.map(\.target))
        var replacementByTarget: [String: String] = [:]
        var contentIDByAttachmentIndex: [Int: String] = [:]

        for (index, url) in urls.enumerated() {
            let target = "attachment:\(url.lastPathComponent)"
            guard referencedTargets.contains(target), replacementByTarget[target] == nil else {
                continue
            }
            let contentID = UUID().uuidString
            replacementByTarget[target] = "cid:\(contentID)"
            contentIDByAttachmentIndex[index] = contentID
        }

        var resolvedBody = body
        for reference in references.reversed() {
            guard let replacement = replacementByTarget[reference.target],
                  let range = Range(reference.range, in: resolvedBody)
            else {
                continue
            }
            resolvedBody.replaceSubrange(range, with: replacement)
        }

        let attachments = try urls.enumerated().map { index, url in
            fileAccess?("read")
            if let contentID = contentIDByAttachmentIndex[index] {
                return try Attachment(
                    fileURL: url,
                    contentID: contentID,
                    isInline: true
                )
            }
            return try Attachment(fileURL: url)
        }
        return (resolvedBody, attachments)
    }

    private static func markdownAttachmentReferences(
        in body: String
    ) -> [(range: NSRange, target: String)] {
        let pattern = #"!?\[(?:\\.|[^\]\\])*\]\([ \t]*(?:<(attachment:[^<>\s()]+)>|(attachment:[^<>\s()]+))(?:[ \t]+(?:\"(?:\\.|[^\"])*\"|'(?:\\.|[^'])*'|\((?:\\.|[^)])*\)))?[ \t]*\)"#
        let expression = try! NSRegularExpression(pattern: pattern)
        let bodyRange = NSRange(body.startIndex..<body.endIndex, in: body)
        let codeRanges = markdownCodeRanges(in: body)

        return expression.matches(in: body, range: bodyRange).compactMap { match in
            let targetNSRange = match.range(at: 1).location != NSNotFound
                ? match.range(at: 1)
                : match.range(at: 2)
            guard !codeRanges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let targetRange = Range(targetNSRange, in: body)
            else {
                return nil
            }
            return (targetNSRange, String(body[targetRange]))
        }
    }

    private static func markdownCodeRanges(in body: String) -> [NSRange] {
        let nsBody = body as NSString
        let inlineCode = try! NSRegularExpression(
            pattern: #"(?<!`)(`+)(?!`).*?\1(?!`)"#
        )
        var ranges: [NSRange] = []
        var activeFence: (marker: Character, count: Int)?
        var location = 0

        while location < nsBody.length {
            let lineRange = nsBody.lineRange(for: NSRange(location: location, length: 0))
            let line = nsBody.substring(with: lineRange)
            let fence = markdownFence(in: line)

            if let currentFence = activeFence {
                ranges.append(lineRange)
                if let fence,
                   fence.marker == currentFence.marker,
                   fence.count >= currentFence.count,
                   fence.remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    activeFence = nil
                }
            } else if let fence {
                activeFence = (fence.marker, fence.count)
                ranges.append(lineRange)
            } else if line.hasPrefix("    ") || line.hasPrefix("\t") {
                ranges.append(lineRange)
            } else {
                ranges.append(contentsOf: inlineCode.matches(in: body, range: lineRange).map(\.range))
            }

            location = NSMaxRange(lineRange)
        }
        return ranges
    }

    private static func markdownFence(
        in line: String
    ) -> (marker: Character, count: Int, remainder: Substring)? {
        var remainder = line[...]
        var indentation = 0
        while remainder.first == " ", indentation < 4 {
            indentation += 1
            remainder.removeFirst()
        }
        guard indentation <= 3,
              let marker = remainder.first,
              marker == "`" || marker == "~"
        else {
            return nil
        }

        let count = remainder.prefix(while: { $0 == marker }).count
        guard count >= 3 else { return nil }
        remainder.removeFirst(count)
        return (marker, count, remainder)
    }
    
    /// Sends a draft email via SMTP.
    /// 
    /// This method orchestrates the full send workflow:
    /// 1. Auto-detects Drafts folder (checks \\Drafts flag, falls back to name matching)
    /// 2. Fetches the draft message
    /// 3. Sends via SMTP (preserving threading headers)
    /// 4. Auto-detects Sent folder (checks \\Sent flag, falls back to name matching)
    /// 5. Appends the sent message to Sent with \\Seen flag
    /// 6. Permanently expunges the draft from Drafts
    ///
    /// - Parameters:
    ///   - uid: UID of the draft message to send
    ///   - serverId: Server identifier
    ///
    /// - Throws: `PostServerError` if the server is not found or SMTP is not configured
    @MCPTool
    public func sendDraft(
        uid: Int,
        serverId: String
    ) async throws {
        // Check SMTP scope
        try await assertScopeAllowed("smtp")
        
        // Get SMTP credentials (from config or keychain)
        let credentials = try await connectionManager.resolveSMTPCredentials(forServer: serverId)
        
        // Create SMTP server instance; the stored mode wins, else it follows the port
        let port = credentials.port != 0 ? credentials.port : 465
        let security = credentials.security ?? .inferred(port: port, isSMTP: true)
        let smtp = SMTPServer(
            host: credentials.host,
            port: port,
            transportSecurity: security.transportSecurity
        )
        
        // Connect and authenticate with SMTP
        try await smtp.connect()
        switch credentials.authentication {
        case .password(let password):
            try await smtp.login(username: credentials.username, password: password)
        case .xoauth2(let key):
            let token = try await connectionManager.accessToken(for: key)
            try await smtp.authenticateXOAUTH2(email: credentials.username, accessToken: token)
        }
        
        // Send the draft via SwiftMail's sendDraft orchestrator
        _ = try await withServer(serverId: serverId) { server in
            try await server.sendDraft(
                uid: UID(UInt32(uid)),
                via: smtp
            )
        }
        
        // Disconnect SMTP
        try await smtp.disconnect()
    }

    /// Watches IMAP IDLE events in real time. Events are delivered as MCP log notifications.
    /// This is a long-running tool call — it blocks until the client disconnects.
    @MCPTool
    public func watchIdleEvents() async throws {
        guard let session = Session.current else {
            throw PostServerError.noSession
        }

        let allowedServerIDs = try await allowedServerIDsForCurrentSession()
        let watchConfigurations = await configuredIdleWatches().filter { config in
            guard let allowedServerIDs else { return true }
            return allowedServerIDs.contains(config.serverId)
        }
        guard !watchConfigurations.isEmpty else {
            throw PostServerError.noIdleEnabledServers
        }

        let activeTargets = watchConfigurations
            .map { "\($0.serverId)/\($0.mailbox)" }
            .sorted()
            .joined(separator: ", ")

        await session.sendLogNotification(LogMessage(
            level: .info,
            logger: "idle",
            data: "Subscribed to IDLE events. Waiting for changes..."
        ))
        await session.sendLogNotification(LogMessage(
            level: .info,
            logger: "idle",
            data: .string("Watching raw IDLE events on \(watchConfigurations.count) mailbox(es): \(activeTargets)")
        ))

        let eventStream = watchConfigurations
            .idleEventStreams(using: connectionManager)
            .mergedIdleEventStream()

        // Forward raw IDLE events while the tool call is active.
        for await rawEvent in eventStream {
            if Task.isCancelled { break }
            await session.sendLogNotification(LogMessage(
                level: .info,
                logger: "idle",
                data: [
                    "server": .string(rawEvent.serverId),
                    "mailbox": .string(rawEvent.mailbox),
                    "event": .string(Self.describeIdleEvent(rawEvent.event))
                ]
            ))
        }
    }

    /// Wraps Markdown-converted HTML with styling for proper email rendering.
    /// Email-safe stylesheet for Markdown-rendered HTML.
    private static let emailStylesheet = """
    body {
        font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
        line-height: 1.6;
        color: #333;
    }
    blockquote {
        border-left: 4px solid #ccc;
        margin: 0.5em 0;
        padding: 0.25em 0 0.25em 1em;
        color: #666;
    }
    blockquote p {
        margin: 0.5em 0 0 0;
    }
    blockquote p:first-child {
        margin-top: 0;
    }
    code {
        background: #f5f5f5;
        border: 1px solid #ddd;
        border-radius: 3px;
        padding: 0.1em 0.3em;
        font-family: "SFMono-Regular", Consolas, "Liberation Mono", Menlo, monospace;
        font-size: 0.9em;
    }
    pre {
        background: #f5f5f5;
        border: 1px solid #ddd;
        border-radius: 4px;
        padding: 0.8em;
        overflow: auto;
    }
    pre code {
        background: none;
        border: none;
        padding: 0;
    }
    h1, h2, h3, h4, h5, h6 {
        margin-top: 1em;
        margin-bottom: 0.5em;
        font-weight: 600;
    }
    h1 { font-size: 1.8em; }
    h2 { font-size: 1.5em; }
    h3 { font-size: 1.3em; }
    table { border-collapse: collapse; width: 100%; margin: 0.8em 0; font-size: 0.95em; }
    th, td { border: 1px solid #999; padding: 0.4em 0.7em; }
    th { background: #dcdcdc; font-weight: 600; }
    tr:nth-child(even) td { background: #f9f9f9; }
    hr {
        border: none;
        border-top: 1px solid #ddd;
        margin: 1em 0;
    }
    a {
        color: #0366d6;
        text-decoration: none;
    }
    a:hover {
        text-decoration: underline;
    }
    """

    /// Wraps plain-text-converted HTML in a minimal email-safe document.
    /// Wraps an HTML fragment in a full document with the email stylesheet.
    private static func wrapHTMLDocument(_ html: String) -> String {
        """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <style>
        \(emailStylesheet)
        </style>
        </head>
        <body>
        \(html)
        </body>
        </html>
        """
    }

    /// Converts plain text into simple HTML paragraphs while preserving newlines.
    private static func plainTextToHTML(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")
        var paragraphs: [String] = []
        var currentParagraph: [String] = []

        for line in lines {
            if line.isEmpty {
                if !currentParagraph.isEmpty {
                    paragraphs.append(currentParagraph.joined(separator: "\n"))
                    currentParagraph.removeAll(keepingCapacity: true)
                }
                continue
            }
            currentParagraph.append(line)
        }

        if !currentParagraph.isEmpty {
            paragraphs.append(currentParagraph.joined(separator: "\n"))
        }

        if paragraphs.isEmpty {
            return "<p></p>"
        }

        return paragraphs
            .map { paragraph in
                let escaped = Self.escapeHTML(paragraph)
                    .replacingOccurrences(of: "\n", with: "<br>\n")
                return "<p>\(escaped)</p>"
            }
            .joined(separator: "\n")
    }

    

    private static func escapeHTML(_ text: String) -> String {
        var escaped = text
        escaped = escaped.replacingOccurrences(of: "&", with: "&amp;")
        escaped = escaped.replacingOccurrences(of: "<", with: "&lt;")
        escaped = escaped.replacingOccurrences(of: ">", with: "&gt;")
        escaped = escaped.replacingOccurrences(of: "\"", with: "&quot;")
        escaped = escaped.replacingOccurrences(of: "'", with: "&#39;")
        return escaped
    }

    /// Sanitizes a string for use as a filename.
    private static func sanitizeFilename(_ name: String) -> String {
        // Strip control characters (0x00-0x1F, 0x7F)
        var cleaned = name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.map(String.init).joined()
        // Replace filesystem-unsafe characters (Unix + Windows)
        cleaned = cleaned.replacingOccurrences(of: "[/\\\\:*?\"<>|]", with: "-", options: .regularExpression)
        // Collapse multiple consecutive dashes
        cleaned = cleaned.replacingOccurrences(of: "-{2,}", with: "-", options: .regularExpression)
        // Trim leading/trailing whitespace, periods, and dashes
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".-"))
        let trimmed = cleaned.trimmingCharacters(in: trimChars)
        // Guard against empty or Windows-reserved names
        let reserved: Set<String> = ["CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"]
        if trimmed.isEmpty || reserved.contains(trimmed.uppercased()) {
            return "message"
        }
        return String(trimmed.prefix(100))
    }

    /// Expands a glob pattern (e.g. `~/docs/*.pdf`) into matching file paths.
    private static func expandGlob(_ pattern: String) -> [String] {
        #if canImport(Musl)
        // musl's glob(3) has neither GLOB_TILDE nor GLOB_BRACE. Brace expansion
        // runs first, then each result gets GLOB_TILDE's `~` and `~user` rules.
        return Array(Set(expandBraces(pattern).flatMap { globMatches(expandTilde($0), flags: 0) })).sorted()
        #else
        return globMatches(pattern, flags: GLOB_TILDE | GLOB_BRACE)
        #endif
    }

    /// A leading `~` or `~user`, the way glob(3) `GLOB_TILDE` expands them.
    /// `~` and `~/` use `$HOME` when it is set, otherwise the current user's
    /// home. `~user` uses the password database. An unknown user is left as written.
    static func expandTilde(_ pattern: String) -> String {
        guard pattern.hasPrefix("~") else { return pattern }
        let rest = pattern.dropFirst()
        let slash = rest.firstIndex(of: "/") ?? rest.endIndex
        let user = rest[..<slash]
        let suffix = rest[slash...]
        let home: String
        if user.isEmpty {
            home = currentHomeDirectory()
        } else if let directory = homeDirectory(forUsername: String(user)) {
            home = directory
        } else {
            return pattern
        }
        return trimmedHomeDirectory(home) + suffix
    }

    private static func currentHomeDirectory() -> String {
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            return home
        }
        return NSHomeDirectory()
    }

    /// Drops one trailing slash so `~user` + `/docs` does not become `//docs`.
    /// `/` itself stays `/`.
    private static func trimmedHomeDirectory(_ home: String) -> String {
        guard home.count > 1, home.hasSuffix("/") else { return home }
        return String(home.dropLast())
    }

    /// Home directory of `username` from the password database, or nil when
    /// that user does not exist. `getpwnam_r` is reentrant; the returned
    /// string is a copy, so the lookup buffer can be freed.
    private static func homeDirectory(forUsername username: String) -> String? {
        username.withCString { name in
            var bufSize = 16_384
            // Darwin imports this name as Int32. Glibc and Musl import it as
            // Int, while sysconf takes Int32 on every platform.
            let suggested = sysconf(CInt(_SC_GETPW_R_SIZE_MAX))
            if suggested > 0 {
                bufSize = Int(suggested)
            }
            for _ in 0..<4 {
                let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: bufSize)
                defer { buffer.deallocate() }
                var pwd = passwd()
                var result: UnsafeMutablePointer<passwd>?
                let status = getpwnam_r(name, &pwd, buffer, bufSize, &result)
                if status == ERANGE {
                    bufSize *= 2
                    continue
                }
                guard status == 0, let result, let dir = result.pointee.pw_dir else {
                    return nil
                }
                let home = String(cString: dir)
                return home.isEmpty ? nil : home
            }
            return nil
        }
    }

    /// `a{b,c}d` → `abd`, `acd`; nested and repeated groups expand recursively.
    /// Used on musl, whose glob(3) has no GLOB_BRACE.
    static func expandBraces(_ pattern: String) -> [String] {
        let chars = Array(pattern)
        guard let open = chars.firstIndex(of: "{") else { return [pattern] }
        var depth = 0
        var commas: [Int] = []
        var close: Int?
        for i in open..<chars.count {
            switch chars[i] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { close = i }
            case "," where depth == 1: commas.append(i)
            default: break
            }
            if close != nil { break }
        }
        guard let close, !commas.isEmpty else {
            // An unmatched or comma-less group is literal; expand what follows it.
            let head = String(chars[...open])
            return expandBraces(String(chars[(open + 1)...])).map { head + $0 }
        }
        let prefix = String(chars[..<open])
        let suffix = String(chars[(close + 1)...])
        let bounds = [open] + commas + [close]
        var results: [String] = []
        for k in 0..<(bounds.count - 1) {
            let option = String(chars[(bounds[k] + 1)..<bounds[k + 1]])
            results += expandBraces(prefix + option + suffix)
        }
        return results
    }

    private static func globMatches(_ pattern: String, flags: Int32) -> [String] {
        var gt = glob_t()
        defer { globfree(&gt) }

        guard glob(pattern, flags, nil, &gt) == 0 else {
            return []
        }

        var results: [String] = []
        #if os(macOS)
        let count = Int(gt.gl_matchc)
        #else
        let count = Int(gt.gl_pathc)
        #endif
        for i in 0..<count {
            if let cStr = gt.gl_pathv[i] {
                results.append(String(cString: cStr))
            }
        }
        return results.sorted()
    }

    /// Runs `operation` on the account's shared primary connection, one operation at a time.
    ///
    /// IMAP keeps the selected mailbox per connection, and operations select a mailbox and
    /// then run further commands. Holding the account's lock for the whole operation stops a
    /// concurrent request's SELECT from landing in between, which made searches return
    /// another mailbox's results and could make move, trash or expunge act on the same UIDs
    /// in the wrong mailbox.
    internal func withServer<T: Sendable>(serverId: String, operation: (SwiftMail.IMAPServer) async throws -> T) async throws -> T {
        try await assertScopeAllowed("imap")
        try await assertServerAccessAllowed(serverId)

        let lock = primaryLock(for: serverId)
        await lock.lock()
        do {
            let result = try await runOnPrimaryConnection(serverId: serverId, operation: operation)
            await lock.unlock()
            return result
        } catch {
            await lock.unlock()
            throw error
        }
    }

    private func runOnPrimaryConnection<T: Sendable>(serverId: String, operation: (SwiftMail.IMAPServer) async throws -> T) async throws -> T {
        do {
            let server = try await connectionManager.connection(for: serverId)
            return try await operation(server)
        } catch {
            guard shouldReconnect(after: error) else {
                throw error
            }

            logger.warning("Operation failed for \(serverId), reconnecting: \(String(describing: error))")
            let server = try await connectionManager.reconnect(for: serverId)
            return try await operation(server)
        }
    }

    /// Runs `operation` on one of the account's extra connections, leased for the whole
    /// operation, so searches and raw downloads neither wait for nor disturb the work on
    /// the primary connection. If the server refuses an extra connection (for example
    /// because of its connection limit), the operation runs on the primary connection.
    internal func withExtraConnection<T: Sendable>(serverId: String, operation: (any MailboxCommandRunning) async throws -> T) async throws -> T {
        try await assertScopeAllowed("imap")
        try await assertServerAccessAllowed(serverId)

        let pool = extraConnectionPool(for: serverId)
        let slot = await pool.acquire()
        do {
            let result = try await runOnExtraConnection(slot: slot, serverId: serverId, operation: operation)
            await pool.release(slot)
            return result
        } catch {
            await pool.release(slot)
            throw error
        }
    }

    private func runOnExtraConnection<T: Sendable>(slot: Int, serverId: String, operation: (any MailboxCommandRunning) async throws -> T) async throws -> T {
        let connection: IMAPNamedConnection
        do {
            connection = try await extraConnection(slot: slot, serverId: serverId)
        } catch {
            logger.warning("No extra connection for \(serverId), using the primary connection: \(String(describing: error))")
            return try await withServer(serverId: serverId) { server in
                try await operation(server)
            }
        }

        do {
            return try await operation(connection)
        } catch {
            guard shouldReconnect(after: error) else {
                throw error
            }

            logger.warning("Extra connection \(slot) failed for \(serverId), reconnecting: \(String(describing: error))")
            try? await connection.disconnect()
            let fresh = try await extraConnection(slot: slot, serverId: serverId)
            return try await operation(fresh)
        }
    }

    /// The account's extra connection for `slot`, connected and logged in. SwiftMail keeps
    /// one connection per name, so the same slot reuses the same connection.
    private func extraConnection(slot: Int, serverId: String) async throws -> IMAPNamedConnection {
        let server = try await connectionManager.connection(for: serverId)
        let connection = try await server.connection(named: "post-extra-\(slot)")
        if await !connection.isConnected {
            try await connection.connect()
        }
        return connection
    }

    private func shouldReconnect(after error: Error) -> Bool {
        if let imapError = error as? IMAPError {
            switch imapError {
            case .connectionFailed, .greetingFailed, .timeout:
                return true
            default:
                break
            }
        }

        let message = String(describing: error).lowercased()
        return message.contains("connection") || message.contains("broken pipe") || message.contains("not connected")
    }

    private func assertServerAccessAllowed(_ serverId: String) async throws {
        guard let allowedServerIDs = try await allowedServerIDsForCurrentSession() else {
            return
        }

        guard allowedServerIDs.contains(serverId) else {
            throw PostServerError.serverAccessDenied(serverId: serverId)
        }
    }

    /// The caller's API key, if it sent one.
    ///
    /// A legacy-era client sends it once in `initialize`, which stores it on the session.
    /// A modern-era client (MCP 2026-07-28 and later) has no `initialize`: it sends the
    /// token in every request's `_meta`, so `Session.accessToken` stays nil and the token
    /// is read from the request context instead.
    internal static func currentAccessToken(session: Session) async -> String? {
        let candidates = [await session.accessToken, RequestContext.current?.meta?.accessToken]
        for candidate in candidates {
            if let token = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
                return token
            }
        }
        return nil
    }

    /// Notes who called over the Unix socket. Over the socket the kernel names the caller's
    /// user, group and process; over every other transport there is nothing to note.
    private func noteSocketCaller(_ session: Session) async {
        guard let peer = await session.peerCredentials else {
            return
        }
        lastSocketCaller = peer
        logger.debug("Tool call over the Unix socket from \(peer)")
    }

    /// Whether a call without a key is refused: once an API key exists, and always on the HTTP
    /// port of remote admin, which other machines reach.
    ///
    /// That port's gate (`authorizeHTTPRequest`) is not enough. SwiftMCP admits a token that an
    /// open session carries without asking the gate, even a key deleted since, and then leaves
    /// the new session without a token, which must not read as "no key needed".
    private func requiresKey(_ session: Session) async -> Bool {
        if apiKeyRequiredForMCP {
            return true
        }
        guard managementAccess.remoteAdmin else {
            return false
        }
        return await session.transport is HTTPSSETransport
    }

    internal func allowedServerIDsForCurrentSession() async throws -> Set<String>? {
        guard let session = Session.current else {
            return nil
        }
        await noteSocketCaller(session)

        guard let accessToken = await Self.currentAccessToken(session: session) else {
            if await requiresKey(session) {
                throw PostServerError.apiKeyRequired
            }
            return nil
        }

        if let cached = scopedServerIDsByToken[accessToken] {
            return cached
        }

        // If startup preflight already loaded all known keys, a cache miss means invalid key.
        if apiKeyScopesPrimed {
            throw PostServerError.invalidAPIKey
        }

        guard let allowedServerIDs = try apiKeyStore.allowedServerIDs(forToken: accessToken) else {
            throw PostServerError.invalidAPIKey
        }

        let allowedSet = Set(allowedServerIDs)
        scopedServerIDsByToken[accessToken] = allowedSet
        return allowedSet
    }
    
    private func assertScopeAllowed(_ scope: String) async throws {
        guard let session = Session.current else {
            return  // No session = no API key required
        }
        
        guard let accessToken = await Self.currentAccessToken(session: session) else {
            if await requiresKey(session) {
                throw PostServerError.apiKeyRequired
            }
            return
        }
        
        // Check cached scopes first
        if let cached = scopesByToken[accessToken] {
            guard cached.contains(scope) else {
                throw PostServerError.scopeRequired(scope: scope)
            }
            return
        }
        
        // Load from keychain if not cached
        guard let record = try apiKeyStore.listKeys().first(where: { $0.token == accessToken }) else {
            throw PostServerError.invalidAPIKey
        }
        
        let scopes = record.effectiveScopes
        scopesByToken[accessToken] = scopes
        
        guard scopes.contains(scope) else {
            throw PostServerError.scopeRequired(scope: scope)
        }
    }

    internal func fetchAdditionalHeaders(for message: Message, using server: SwiftMail.IMAPServer) async -> [String: String]? {
        // SwiftMail 1.3.1+ populates additionalFields during fetchMessages
        return message.header.additionalFields
    }

    internal func messageHeader(from message: Message) -> MessageHeader {
        messageHeader(from: message.header)
    }

    internal func messageHeader(from info: MessageInfo) -> MessageHeader {
        let sanitizedSubject = UnicodeAbuseSummary.sanitize(info.subject ?? "(No Subject)", field: "Subject")

        return MessageHeader(
            uid: info.uid.map { Int($0.value) } ?? Int(info.sequenceNumber.value),
            from: info.from ?? "Unknown",
            subject: sanitizedSubject.text,
            date: formatDate(info.date),
            flags: MessageFlags(info.flags),
            unicodeAbuse: sanitizedSubject.unicodeAbuse
        )
    }

    /// Fetches the header data for `identifiers` in chunks, so a large set never becomes one
    /// oversized response.
    internal func fetchInfos<T: MessageIdentifier>(
        for identifiers: [T],
        using connection: any MailboxCommandRunning
    ) async throws -> [MessageInfo] {
        let chunkSize = 200
        var infos: [MessageInfo] = []
        var start = identifiers.startIndex
        while start < identifiers.endIndex {
            let end = identifiers.index(start, offsetBy: chunkSize, limitedBy: identifiers.endIndex) ?? identifiers.endIndex
            infos.append(contentsOf: try await connection.fetchHeaderInfos(using: MessageIdentifierSet(Array(identifiers[start..<end]))))
            start = end
        }
        return infos
    }

    /// Fetches the header data for `identifiers` as `MessageHeader`s, without the bodies.
    internal func fetchHeaders<T: MessageIdentifier>(
        for identifiers: [T],
        using connection: any MailboxCommandRunning
    ) async throws -> [MessageHeader] {
        try await fetchInfos(for: identifiers, using: connection).map { messageHeader(from: $0) }
    }

    /// The message's header data and part structure, without the data of any part.
    ///
    /// SwiftMail's `fetchMessages(using:)` downloads every part, attachments included. Starting
    /// from the outline, each tool downloads only the parts it uses (see `downloading`).
    internal func fetchOutline(uid: UID, using server: IMAPServer) async throws -> Message? {
        guard let info = try await server.fetchMessageInfo(for: uid) else {
            return nil
        }
        return Message(header: info, parts: try await server.fetchStructure(uid))
    }

    /// `message` with the data of `parts` downloaded; every other part stays without data.
    internal func downloading(
        _ parts: [MessagePart],
        of message: Message,
        uid: UID,
        using server: IMAPServer
    ) async throws -> Message {
        let sections = Set(parts.map(\.section))
        var filled = message.parts
        for index in filled.indices where sections.contains(filled[index].section) {
            filled[index].data = try await server.fetchPart(section: filled[index].section, of: uid)
        }
        return Message(header: message.header, parts: filled)
    }

    internal func messageDetail(from message: Message, additionalHeaders: [String: String]? = nil) -> MessageDetail {
        let attachments = message.attachments.map {
            AttachmentInfo(
                filename: $0.filename ?? $0.suggestedFilename,
                contentType: $0.contentType
            )
        }

        let messageId = message.header.messageId?.description
        let referencesString = message.header.references?.map { $0.description }.joined(separator: " ")

        let filteredHeaders = Self.filterNoiseHeaders(additionalHeaders ?? message.header.additionalFields ?? [:])
        let sanitizedSubject = UnicodeAbuseSummary.sanitize(message.subject ?? "(No Subject)", field: "Subject")
        let sanitizedTextBody = message.textBody.map { UnicodeAbuseSummary.sanitize($0, field: "Body") }
        let sanitizedHTMLBody = message.htmlBody.map { UnicodeAbuseSummary.sanitize($0, field: "Body") }

        return MessageDetail(
            uid: messageUID(from: message),
            from: message.from ?? "Unknown",
            to: message.to,
            cc: message.cc.isEmpty ? nil : message.cc,
            subject: sanitizedSubject.text,
            date: formatDate(message.date),
            textBody: sanitizedTextBody?.text,
            htmlBody: sanitizedHTMLBody?.text,
            attachments: attachments,
            additionalHeaders: filteredHeaders.isEmpty ? nil : filteredHeaders,
            messageId: messageId,
            references: referencesString,
            unicodeAbuse: UnicodeAbuseSummary.combine([
                sanitizedSubject.unicodeAbuse,
                sanitizedTextBody?.unicodeAbuse,
                sanitizedHTMLBody?.unicodeAbuse
            ])
        )
    }

    private func messageUID(from message: Message) -> Int {
        if let uid = message.uid {
            return Int(uid.value)
        }
        return Int(message.sequenceNumber.value)
    }

    internal func formatDate(_ date: Date?) -> String {
        guard let date else {
            return ""
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    internal func parseISO8601Date(_ value: String, field: String) throws -> Date {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)

        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: trimmed) {
            return date
        }

        let withoutFractional = ISO8601DateFormatter()
        withoutFractional.formatOptions = [.withInternetDateTime]
        if let date = withoutFractional.date(from: trimmed) {
            return date
        }

        let dateOnly = ISO8601DateFormatter()
        dateOnly.formatOptions = [.withFullDate]
        if let date = dateOnly.date(from: trimmed) {
            return date
        }

        throw PostServerError.invalidDate(field, value)
    }

    internal func parseFlags(_ value: String) throws -> [SwiftMail.Flag] {
        let parsed = value
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map(parseFlag)

        guard !parsed.isEmpty else {
            throw PostServerError.invalidFlags(value)
        }

        return parsed
    }

    private func parseFlag(_ value: String) -> SwiftMail.Flag {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.hasPrefix("\\") ? String(trimmed.dropFirst()) : trimmed

        switch normalized.lowercased() {
        case "seen":
            return .seen
        case "answered":
            return .answered
        case "flagged":
            return .flagged
        case "deleted":
            return .deleted
        case "draft":
            return .draft
        default:
            return .custom(normalized)
        }
    }

    internal func specialUseDescription(for attributes: Mailbox.Info.Attributes) -> String? {
        var tags: [String] = []

        if attributes.contains(.inbox) { tags.append("\\Inbox") }
        if attributes.contains(.archive) { tags.append("\\Archive") }
        if attributes.contains(.drafts) { tags.append("\\Drafts") }
        if attributes.contains(.flagged) { tags.append("\\Flagged") }
        if attributes.contains(.junk) { tags.append("\\Junk") }
        if attributes.contains(.sent) { tags.append("\\Sent") }
        if attributes.contains(.trash) { tags.append("\\Trash") }

        guard !tags.isEmpty else {
            return nil
        }

        return tags.joined(separator: ",")
    }
}

public typealias PostProxy = PostServer.Client

public extension PostServer.Client {
    static var serverName: String { "Post" }
}
