import Foundation

public struct PostConfiguration: Codable, Sendable {
  public struct ServerConfiguration: Codable, Sendable {
    public struct Credentials: Codable, Sendable {
      public let host: String
      public let port: Int
      public let username: String
      public let password: String
      /// Connection mode; when absent it is derived from the port.
      public let security: ConnectionSecurity?

      public init(
        host: String, port: Int, username: String, password: String,
        security: ConnectionSecurity? = nil
      ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.security = security
      }

      private enum CodingKeys: String, CodingKey {
        case host, port, username, password, security
      }

      /// A login whose password was moved into the secret store (`post credential import`)
      /// has no `password` key any more; it decodes with an empty password.
      public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decode(String.self, forKey: .host)
        port = try container.decode(Int.self, forKey: .port)
        username = try container.decode(String.self, forKey: .username)
        password = try container.decodeIfPresent(String.self, forKey: .password) ?? ""
        security = try container.decodeIfPresent(ConnectionSecurity.self, forKey: .security)
      }

      /// The login carries a password, in plain text in the configuration file.
      public var hasPassword: Bool { !password.isEmpty }
    }
    
    public struct SMTPConfiguration: Codable, Sendable {
      public let credentials: Credentials?
      
      public init(credentials: Credentials? = nil) {
        self.credentials = credentials
      }
    }

    public let command: String?
    public let idle: Bool?
    public let idleMailbox: String?
    public let credentials: Credentials?
    public let smtp: SMTPConfiguration?

    public init(
      command: String? = nil, idle: Bool? = nil, idleMailbox: String? = nil,
      credentials: Credentials? = nil, smtp: SMTPConfiguration? = nil
    ) {
      self.command = command
      self.idle = idle
      self.idleMailbox = idleMailbox
      self.credentials = credentials
      self.smtp = smtp
    }

    /// The logins of this server that have a plain-text password in the configuration file.
    public var loginsWithPasswords: [CredentialProtocol] {
      var logins: [CredentialProtocol] = []
      if credentials?.hasPassword == true { logins.append(.imap) }
      if smtp?.credentials?.hasPassword == true { logins.append(.smtp) }
      return logins
    }

    /// The login of `credentialProtocol` written in the configuration file, if any.
    public func login(for credentialProtocol: CredentialProtocol) -> Credentials? {
      switch credentialProtocol {
      case .imap: return credentials
      case .smtp: return smtp?.credentials
      }
    }
  }

  public struct ResolvedCredentials: Sendable {
    public let host: String
    public let port: Int
    public let username: String
    public let password: String
    /// Set when the account authenticates with an OAuth token; `password` is empty then.
    public let oauth: OAuthCredentialKey?
    /// Stored connection mode; nil means derive it from the port.
    public let security: ConnectionSecurity?

    public init(
      host: String, port: Int, username: String, password: String,
      oauth: OAuthCredentialKey? = nil, security: ConnectionSecurity? = nil
    ) {
      self.host = host
      self.port = port
      self.username = username
      self.password = password
      self.oauth = oauth
      self.security = security
    }

    /// The stored connection mode, or the one implied by the port.
    public func effectiveSecurity(isSMTP: Bool) -> ConnectionSecurity {
      security ?? .inferred(port: port, isSMTP: isSMTP)
    }

    public enum Authentication: Sendable, Equatable {
      case password(String)
      case xoauth2(OAuthCredentialKey)
    }

    /// How to authenticate: XOAUTH2 for OAuth accounts, a password login otherwise.
    public var authentication: Authentication {
      if let oauth { return .xoauth2(oauth) }
      return .password(password)
    }
  }

  public let servers: [String: ServerConfiguration]
  public let httpPort: Int?
  /// Where the daemon's Unix socket lives, if not in the default place (see `DaemonSocket`).
  public let socketPath: String?
  /// Client-only expected daemon UID or account name; never grants daemon permission.
  public let socketOwner: SocketOwner?
  /// A group, by name or numeric ID, whose members may manage API keys and credentials
  /// over the daemon's socket next to the daemon's own user and root. When set, the
  /// socket is created `0660` with this group. In `~/.post.json` a string or a number.
  public let adminGroup: String?
  /// Lets a client with an admin key manage API keys and credentials over HTTP, through a
  /// TLS-terminating proxy in `trustedProxies` (#82). Off unless set, so `httpPort` alone
  /// never exposes management. With it, every HTTP request needs a valid key.
  public let remoteAdmin: Bool
  /// The reverse proxies, as IP addresses or CIDR ranges, whose `X-Forwarded-Proto` and
  /// `X-Forwarded-For` the daemon believes. A request from anywhere else is plain HTTP to it.
  public let trustedProxies: [String]

  public init(
    servers: [String: ServerConfiguration], httpPort: Int?, socketPath: String? = nil,
    socketOwner: SocketOwner? = nil, adminGroup: String? = nil, remoteAdmin: Bool = false, trustedProxies: [String] = []
  ) {
    self.servers = servers
    self.httpPort = httpPort
    self.socketPath = socketPath
    self.socketOwner = socketOwner
    self.adminGroup = adminGroup
    self.remoteAdmin = remoteAdmin
    self.trustedProxies = trustedProxies
  }

  private enum CodingKeys: String, CodingKey {
    case servers
    case httpPort
    case socketPath
    case socketOwner
    case adminGroup
    case remoteAdmin
    case trustedProxies
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(servers, forKey: .servers)
    try container.encodeIfPresent(httpPort, forKey: .httpPort)
    try container.encodeIfPresent(socketPath, forKey: .socketPath)
    try container.encodeIfPresent(socketOwner, forKey: .socketOwner)
    try container.encodeIfPresent(adminGroup, forKey: .adminGroup)
    if remoteAdmin {
      try container.encode(remoteAdmin, forKey: .remoteAdmin)
    }
    if !trustedProxies.isEmpty {
      try container.encode(trustedProxies, forKey: .trustedProxies)
    }
  }

  /// Both client settings are read once from the same verified descriptor.
  public static func clientSocketSettings(in fileURL: URL = PostConfiguration.defaultFileURL) throws -> ClientSocketSettings {
    try verifiedClientSocketSettings(in: fileURL)
  }

  public static func socketPathSetting(in fileURL: URL = PostConfiguration.defaultFileURL) throws -> String? {
    try clientSocketSettings(in: fileURL).socketPath
  }

  private struct LegacyIMAPServerConfiguration: Decodable {
    let id: String
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    httpPort = try container.decodeIfPresent(Int.self, forKey: .httpPort)
    socketPath = try container.decodeIfPresent(String.self, forKey: .socketPath)
    socketOwner = try container.decodeIfPresent(SocketOwner.self, forKey: .socketOwner)
    if let number = try? container.decodeIfPresent(Int.self, forKey: .adminGroup) {
      adminGroup = String(number)
    } else {
      adminGroup = try container.decodeIfPresent(String.self, forKey: .adminGroup)
    }
    remoteAdmin = try container.decodeIfPresent(Bool.self, forKey: .remoteAdmin) ?? false
    trustedProxies = try container.decodeIfPresent([String].self, forKey: .trustedProxies) ?? []

    do {
      servers =
        try container.decodeIfPresent([String: ServerConfiguration].self, forKey: .servers) ?? [:]
    } catch {
      if let legacyServers = try? container.decode(
        [LegacyIMAPServerConfiguration].self, forKey: .servers)
      {
        throw PostConfigurationError.legacyServerArrayFormatDetected(ids: legacyServers.map(\.id))
      }
      throw error
    }
  }

  public static var defaultFileURL: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".post.json")
  }

  /// The configuration file alone, without the logins of the secret store; nil if there is no file.
  public static func loadFile(from fileURL: URL = PostConfiguration.defaultFileURL) throws
    -> PostConfiguration?
  {
    guard FileManager.default.fileExists(atPath: fileURL.path) else {
      return nil
    }
    let data = try Data(contentsOf: fileURL)
    return try JSONDecoder().decode(PostConfiguration.self, from: data)
  }

  /// The configuration file merged with the secret store: every server with a stored IMAP
  /// login is configured, with default settings unless the file lists it.
  ///
  /// - Parameters:
  ///   - credentialStore: Where the logins are kept.
  ///   - allowingNoServers: Return an empty configuration instead of throwing
  ///     `noServersConfigured`. The daemon starts without servers, so the first login
  ///     can be stored through it.
  public static func load(
    from fileURL: URL = PostConfiguration.defaultFileURL,
    credentialStore: CredentialStore = CredentialStore(),
    allowingNoServers: Bool = false
  ) throws -> PostConfiguration {
    let file = try loadFile(from: fileURL)
    var mergedServers = file?.servers ?? [:]

    if let storedItems = try? credentialStore.list() {
      for item in storedItems {
        if mergedServers[item.id] == nil {
          // Auto-generate server entry with default settings
          mergedServers[item.id] = ServerConfiguration()
        }
      }
    }

    guard allowingNoServers || !mergedServers.isEmpty else {
      throw PostConfigurationError.noServersConfigured
    }

    return PostConfiguration(
      servers: mergedServers, httpPort: file?.httpPort, socketPath: file?.socketPath,
      socketOwner: file?.socketOwner, adminGroup: file?.adminGroup, remoteAdmin: file?.remoteAdmin ?? false,
      trustedProxies: file?.trustedProxies ?? [])
  }

  /// A copy with `servers` replaced and every other setting kept.
  public func replacingServers(_ servers: [String: ServerConfiguration]) -> PostConfiguration {
    PostConfiguration(
      servers: servers, httpPort: httpPort, socketPath: socketPath, socketOwner: socketOwner, adminGroup: adminGroup,
      remoteAdmin: remoteAdmin, trustedProxies: trustedProxies)
  }

  /// The servers whose logins still have plain-text passwords in the configuration file,
  /// sorted by ID, with which logins those are.
  public var serversWithPasswordsInFile: [(id: String, logins: [CredentialProtocol])] {
    servers.keys.sorted().compactMap { id in
      let logins = servers[id]?.loginsWithPasswords ?? []
      return logins.isEmpty ? nil : (id, logins)
    }
  }

  /// The warning the daemon logs at start while `serversWithPasswordsInFile` is not empty;
  /// nil when no password is left in the file.
  public func passwordsInFileWarning(file: URL = PostConfiguration.defaultFileURL, store: String) -> String? {
    let ids = serversWithPasswordsInFile.map(\.id)
    guard !ids.isEmpty else { return nil }
    let list = ids.map { "'\($0)'" }.joined(separator: ", ")
    let noun = ids.count == 1 ? "server" : "servers"
    return """
      \(Self.displayPath(of: file)) still holds plain-text passwords for \(noun) \(list). \
      They keep working; move them into \(store) with `post credential import`.
      """
  }

  /// A path for messages, with the home folder written as `~`.
  public static func displayPath(of fileURL: URL) -> String {
    let path = fileURL.path
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if !home.isEmpty, home != "/", path.hasPrefix(home + "/") {
      return "~" + path.dropFirst(home.count)
    }
    return path
  }

  public func server(withID id: String) -> ServerConfiguration? {
    servers[id]
  }

  public var defaultServerID: String? {
    servers.keys.sorted().first
  }

  /// The IMAP login of a server: from the secret store first, then inline in the config.
  public func resolveCredentials(
    forServer id: String, store: CredentialStore = CredentialStore()
  ) throws -> ResolvedCredentials {
    guard let server = server(withID: id) else {
      throw PostConfigurationError.unknownServer(id)
    }

    if let entry = try store.oauthCredentials(forLabel: id) {
      return ResolvedCredentials(
        host: entry.credential.host,
        port: entry.credential.port,
        username: entry.oauth.email,
        password: "",
        oauth: OAuthCredentialKey(label: id, service: .imap)
      )
    }
    if let storedEntry = try store.fullCredentials(forLabel: id) {
      return ResolvedCredentials(
        host: storedEntry.credential.host,
        port: storedEntry.credential.port,
        username: storedEntry.credential.username,
        password: storedEntry.password,
        security: storedEntry.credential.security
      )
    }

    if let inline = server.credentials, !inline.password.isEmpty {
      return ResolvedCredentials(
        host: inline.host,
        port: inline.port,
        username: inline.username,
        password: inline.password,
        security: inline.security
      )
    }

    throw PostConfigurationError.noCredentials(server: id)
  }
}

public enum PostConfigurationError: Error, LocalizedError, Sendable {

  case noServersConfigured
  case unknownServer(String)
  case noCredentials(server: String)
  case noSMTPCredentials(String)
  case legacyServerArrayFormatDetected(ids: [String])

  public var errorDescription: String? {
    switch self {

    case .noServersConfigured:
      return "No IMAP servers configured in ~/.post.json or the keychain."
    case .unknownServer(let id):
      return "Unknown server ID '\(id)'."
    case .noCredentials(let server):
      return
        "No credentials found for server '\(server)'. Use `post credential set --server \(server)` or add servers.\(server).credentials in ~/.post.json."
    case .noSMTPCredentials(let server):
      return
        "No SMTP credentials found for server '\(server)'. Use `post credential set --server \(server) --protocol smtp` to configure SMTP credentials separately."
    case .legacyServerArrayFormatDetected(let ids):
      let listedIDs = ids.isEmpty ? "<none>" : ids.joined(separator: ", ")
      return """
        Detected legacy server format in ~/.post.json (`servers` as an array, IDs: \(listedIDs)).
        Please migrate to dictionary format:
        {
          "servers": {
            "<server-id>": {
              "idle": true,
              "idleMailbox": "INBOX",
              "command": "/path/to/script.sh"
            }
          }
        }
        """
    }
  }
}
