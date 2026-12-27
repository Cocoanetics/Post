#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import SwiftMCP
import XCTest
@testable import PostServer
@testable import post

/// Managing API keys and credentials through the daemon (#71): only over the Unix socket,
/// only for the daemon's user, root or the admin group, and with immediate effect.
///
/// Every test keeps its secrets in an `InMemorySecretStore` and its configuration in a
/// temporary file; none touches the Keychain or `~/.post.json`.
final class DaemonManagementTests: XCTestCase {
    private var cleanup: [String] = []
    private var daemons: [Daemon] = []

    override func tearDown() async throws {
        for daemon in daemons {
            try? await daemon.transport.stop()
            await daemon.server.shutdown()
        }
        daemons = []
        for path in cleanup {
            try? FileManager.default.removeItem(atPath: path)
        }
        cleanup = []
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private struct Daemon {
        let server: PostServer
        let secrets: InMemorySecretStore
        let socketPath: String
        let transport: UnixSocketTransport
        let configurationFile: URL
    }

    /// A PostServer on a real Unix socket in a short folder under /tmp.
    private func startDaemon(
        configurationJSON: String? = nil,
        secrets: InMemorySecretStore = InMemorySecretStore(),
        policy: ManagementAccessPolicy = ManagementAccessPolicy()
    ) async throws -> Daemon {
        let folder = try makeShortTemporaryFolder()
        let configurationFile = URL(fileURLWithPath: folder).appendingPathComponent("post.json")
        if let configurationJSON {
            try Data(configurationJSON.utf8).write(to: configurationFile)
        }
        let configuration = try PostServer.loadDaemonConfiguration(from: configurationFile, secretStore: secrets)
        let server = PostServer(
            configuration: configuration, secretStore: secrets,
            configurationFile: configurationFile, managementAccess: policy)
        _ = try await server.primeAPIKeyScopes()

        let socketPath = folder + "/postd.sock"
        try DaemonSocket.validateDirectory(forSocketAt: socketPath)
        let transport = UnixSocketTransport(server: server, path: socketPath)
        try await transport.start()
        let daemon = Daemon(server: server, secrets: secrets, socketPath: socketPath, transport: transport, configurationFile: configurationFile)
        daemons.append(daemon)
        return daemon
    }

    /// A client over stdio handles: a transport without peer credentials, like TCP or HTTP.
    private func stdioClient(to server: PostServer, token: String? = nil) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    /// A client over the daemon's socket, optionally carrying an API key.
    private func socketClient(_ daemon: Daemon, token: String? = nil) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: daemon.socketPath)))
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    private func makeShortTemporaryFolder() throws -> String {
        var template = Array("/tmp/postmgmt.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let path = String(cString: created)
        cleanup.append(path)
        return path
    }

    private func assertThrows<T>(
        _ expression: @autoclosure () async throws -> T,
        containing fragment: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await expression()
            XCTFail("expected an error containing '\(fragment)'", file: file, line: line)
        } catch {
            let text = String(describing: error) + " " + error.localizedDescription
            XCTAssertTrue(text.contains(fragment), "unexpected error: \(text)", file: file, line: line)
        }
    }

    private static let twoServers = """
        {"servers": {
          "work": {"credentials": {"host": "imap.work.invalid", "port": 993, "username": "me@work", "password": "old-secret"}},
          "home": {"credentials": {"host": "imap.home.invalid", "port": 993, "username": "me@home", "password": "home-secret"}}
        }}
        """

    // MARK: - API keys take effect at once

    func testNewKeyWorksAndDeletedKeyIsRefusedOnTheNextRequest() async throws {
        let secrets = InMemorySecretStore()
        // A key exists before the daemon starts, so the cache is primed and keys are required.
        _ = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["home"])
        let daemon = try await startDaemon(configurationJSON: Self.twoServers, secrets: secrets)

        let (admin, adminClient) = try await socketClient(daemon)
        defer { Task { await admin.disconnect() } }

        let created = try await adminClient.createAPIKey(servers: ["work"], scopes: ["imap"])
        XCTAssertEqual(created.servers, ["work"])
        XCTAssertEqual(created.scopes, ["imap"])

        // The next request with the new key works, without a reload.
        let (agent, agentClient) = try await stdioClient(to: daemon.server, token: created.token)
        defer { Task { await agent.disconnect() } }
        let visible = try await agentClient.listServers().map(\.id)
        XCTAssertEqual(visible, ["work"])

        let listed = try await adminClient.listAPIKeys()
        XCTAssertEqual(Set(listed.map(\.token)).count, 2)
        XCTAssertTrue(listed.contains { $0.token == created.token })

        _ = try await adminClient.deleteAPIKey(token: created.token)

        // The very next request with the deleted key is refused, on the same connection.
        await assertThrows(try await agentClient.listServers(), containing: "Invalid API key")
        let remaining = try await adminClient.listAPIKeys()
        XCTAssertFalse(remaining.contains { $0.token == created.token })
    }

    func testFirstKeyMakesKeysRequiredImmediately() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)

        let (open, openClient) = try await stdioClient(to: daemon.server)
        defer { Task { await open.disconnect() } }
        let before = try await openClient.listServers().map(\.id)
        XCTAssertEqual(before, ["home", "work"], "without any key, no key is needed")

        let (admin, adminClient) = try await socketClient(daemon)
        defer { Task { await admin.disconnect() } }
        let key = try await adminClient.createAPIKey(servers: ["home"], scopes: nil)
        XCTAssertEqual(key.scopes, ["imap"], "imap is the default scope")

        await assertThrows(try await openClient.listServers(), containing: "API key is required")

        // Management itself never needs a key: the caller's user authorizes it.
        let keys = try await adminClient.listAPIKeys()
        XCTAssertEqual(keys.map(\.token), [key.token])

        // Deleting the last key lifts the requirement again.
        _ = try await adminClient.deleteAPIKey(token: key.token)
        let after = try await openClient.listServers().map(\.id)
        XCTAssertEqual(after, ["home", "work"])
    }

    func testCreateAPIKeyValidatesInput() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)
        let (admin, client) = try await socketClient(daemon)
        defer { Task { await admin.disconnect() } }

        await assertThrows(try await client.createAPIKey(servers: [" "], scopes: nil), containing: "At least one server ID")
        await assertThrows(try await client.createAPIKey(servers: ["work"], scopes: ["pop3"]), containing: "Invalid scopes")
        await assertThrows(try await client.deleteAPIKey(token: "not-a-uuid"), containing: "valid UUID")
    }

    // MARK: - Who may manage

    func testRefusedWithoutPeerCredentials() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)

        // In-process: no session at all.
        await assertThrows(try await daemon.server.listAPIKeys(), containing: "only available to local callers")
        await assertThrows(
            try await daemon.server.createAPIKey(servers: ["work"], scopes: nil),
            containing: "only available to local callers")

        // A transport without peer credentials (as TCP/Bonjour and HTTP are).
        let (proxy, client) = try await stdioClient(to: daemon.server)
        defer { Task { await proxy.disconnect() } }
        await assertThrows(try await client.listAPIKeys(), containing: "only available to local callers")
        await assertThrows(try await client.listCredentials(credentialProtocol: nil), containing: "only available to local callers")
        let keys = try APIKeyStore(store: daemon.secrets).listKeys()
        XCTAssertTrue(keys.isEmpty, "nothing was created")
    }

    func testScopedKeyCannotReachManagementOverAnyTransport() async throws {
        let secrets = InMemorySecretStore()
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"], scopes: ["imap", "smtp"])
        let daemon = try await startDaemon(configurationJSON: Self.twoServers, secrets: secrets)

        let (proxy, client) = try await stdioClient(to: daemon.server, token: scoped.token)
        defer { Task { await proxy.disconnect() } }
        // The key is valid for normal tools…
        let ids = try await client.listServers().map(\.id)
        XCTAssertEqual(ids, ["work"])
        // …and grants none of the management tools.
        let refused = "only available to local callers"
        await assertThrows(try await client.createAPIKey(servers: ["home"], scopes: nil), containing: refused)
        await assertThrows(try await client.listAPIKeys(), containing: refused)
        await assertThrows(try await client.deleteAPIKey(token: scoped.token), containing: refused)
        await assertThrows(try await client.credentialDefaults(server: "work", credentialProtocol: .imap), containing: refused)
        await assertThrows(
            try await client.setCredential(
                server: "work", credentialProtocol: .imap, host: "evil.invalid", port: 993, username: "x",
                password: "y", security: nil),
            containing: refused)
        await assertThrows(
            try await client.storeOAuthCredential(
                server: "work", host: "evil.invalid", port: 993, email: "x@y", clientID: "c", clientSecret: nil,
                accessToken: "a", refreshToken: "r", expiresAt: nil,
                tokenEndpoint: URL(string: "https://evil.invalid/token")!, smtpHost: nil, smtpPort: nil),
            containing: refused)
        await assertThrows(try await client.deleteCredential(server: "work", credentialProtocol: .imap), containing: refused)
        await assertThrows(try await client.listCredentials(credentialProtocol: nil), containing: refused)

        XCTAssertEqual(try APIKeyStore(store: secrets).listKeys().map(\.token), [scoped.token], "the key still exists")
        XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
    }

    func testDisallowedPeerIsRefusedOverTheSocketEvenWithAKey() async throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root is always allowed, so the refusal cannot be shown as root")
        let secrets = InMemorySecretStore()
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"])
        // The daemon pretends to run as another user: our real uid is then a stranger's.
        let daemon = try await startDaemon(
            configurationJSON: Self.twoServers, secrets: secrets,
            policy: ManagementAccessPolicy(ownerUID: me &+ 4242))

        let (proxy, client) = try await socketClient(daemon, token: scoped.token)
        defer { Task { await proxy.disconnect() } }
        await assertThrows(try await client.listAPIKeys(), containing: "uid \(me)")
        await assertThrows(try await client.createAPIKey(servers: ["home"], scopes: nil), containing: "none of them")
        XCTAssertEqual(try APIKeyStore(store: secrets).listKeys().count, 1)
    }

    func testAdminGroupMemberIsAllowedOverTheSocket() async throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root is always allowed")
        let daemon = try await startDaemon(
            configurationJSON: Self.twoServers,
            policy: ManagementAccessPolicy(ownerUID: me &+ 4242, adminGroupID: UInt32(getegid())))

        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }
        let keys = try await client.listAPIKeys()
        XCTAssertTrue(keys.isEmpty)
    }

    func testPolicy() throws {
        let policy = ManagementAccessPolicy(ownerUID: 501, adminGroupID: 80)
        XCTAssertTrue(policy.allows(PeerCredentials(uid: 501, gid: 20, pid: 1)), "the daemon's own user")
        XCTAssertTrue(policy.allows(PeerCredentials(uid: 0, gid: 0, pid: 1)), "root")
        XCTAssertTrue(policy.allows(PeerCredentials(uid: 502, gid: 80, pid: 1)), "the admin group")
        XCTAssertFalse(policy.allows(PeerCredentials(uid: 502, gid: 20, pid: 1)), "another user")
        XCTAssertFalse(ManagementAccessPolicy(ownerUID: 501).allows(PeerCredentials(uid: 502, gid: 80, pid: nil)), "no admin group configured")

        XCTAssertTrue(policy.isDaemonUser(PeerCredentials(uid: 501, gid: 20, pid: 1)))
        XCTAssertTrue(policy.isDaemonUser(PeerCredentials(uid: 0, gid: 0, pid: 1)), "root")
        XCTAssertFalse(policy.isDaemonUser(PeerCredentials(uid: 502, gid: 80, pid: 1)), "the admin group may manage, no more")

        XCTAssertThrowsError(try policy.authorize(nil)) { error in
            XCTAssertEqual(error as? ManagementAccessError, .notOverSocket)
        }
        XCTAssertThrowsError(try policy.authorize(PeerCredentials(uid: 502, gid: 20, pid: 7))) { error in
            XCTAssertEqual(error as? ManagementAccessError, .notPermitted(uid: 502, gid: 20))
        }
        XCTAssertNoThrow(try policy.authorize(PeerCredentials(uid: 501, gid: 20, pid: 7)))
    }

    func testAdminGroupResolution() throws {
        XCTAssertEqual(try ManagementAccessPolicy.resolveGroup("80"), 80)
        XCTAssertEqual(try ManagementAccessPolicy.resolveGroup(" 0 "), 0)
        let gid = getegid()
        if let entry = getgrgid(gid), let name = entry.pointee.gr_name {
            XCTAssertEqual(try ManagementAccessPolicy.resolveGroup(String(cString: name)), UInt32(gid))
        }
        XCTAssertThrowsError(try ManagementAccessPolicy.resolveGroup("no-such-group-\(UUID().uuidString.prefix(8))")) { error in
            guard case .unknownGroup? = error as? ManagementAccessError else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testAdminGroupSettingDecodesNameOrNumber() throws {
        let decoder = JSONDecoder()
        let named = try decoder.decode(PostConfiguration.self, from: Data(#"{"adminGroup": "staff"}"#.utf8))
        XCTAssertEqual(named.adminGroup, "staff")
        let numbered = try decoder.decode(PostConfiguration.self, from: Data(#"{"adminGroup": 20}"#.utf8))
        XCTAssertEqual(numbered.adminGroup, "20")
        let none = try decoder.decode(PostConfiguration.self, from: Data(#"{"servers": {}}"#.utf8))
        XCTAssertNil(none.adminGroup)
    }

    // MARK: - Credentials

    func testCredentialSetThroughTheDaemonIsWhatTheNextConnectionUses() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let before = try await daemon.server.connectionManager.resolveCredentials(forServer: "work")
        XCTAssertEqual(before.password, "old-secret", "the inline login from the file")

        let defaults = try await client.credentialDefaults(server: "work", credentialProtocol: .imap)
        XCTAssertEqual(defaults.host, "imap.work.invalid")
        XCTAssertEqual(defaults.username, "me@work")
        XCTAssertTrue(defaults.hasPassword)

        let stored = try await client.setCredential(
            server: "work", credentialProtocol: .imap, host: "imap.new.invalid", port: 143, username: "new@work",
            password: "new-secret", security: "starttls")
        XCTAssertEqual(stored.host, "imap.new.invalid")
        XCTAssertEqual(stored.security, "starttls")
        XCTAssertEqual(stored.store, "memory")

        // The next connection resolves the stored login.
        let after = try await daemon.server.connectionManager.resolveCredentials(forServer: "work")
        XCTAssertEqual(after.host, "imap.new.invalid")
        XCTAssertEqual(after.port, 143)
        XCTAssertEqual(after.username, "new@work")
        XCTAssertEqual(after.password, "new-secret")
        XCTAssertEqual(after.effectiveSecurity(isSMTP: false), .starttls)
        let work = try await client.listServers().first { $0.id == "work" }
        XCTAssertEqual(work?.host, "imap.new.invalid")

        // SMTP falls back to the stored IMAP host and username, resolved in the daemon.
        let smtpDefaults = try await client.credentialDefaults(server: "work", credentialProtocol: .smtp)
        XCTAssertEqual(smtpDefaults.host, "imap.new.invalid")
        XCTAssertEqual(smtpDefaults.username, "new@work")
        XCTAssertNil(smtpDefaults.port, "an IMAP port is never used for SMTP")
        XCTAssertFalse(smtpDefaults.hasPassword)
        XCTAssertEqual(smtpDefaults.defaultPort, 465)
        let smtp = try await client.setCredential(
            server: "work", credentialProtocol: .smtp, host: nil, port: nil, username: nil,
            password: "smtp-secret", security: nil)
        XCTAssertEqual(smtp.host, "imap.new.invalid")
        XCTAssertEqual(smtp.port, 465)
        let sending = try await daemon.server.connectionManager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(sending.password, "smtp-secret")

        // A password may be left out when the file has one.
        let fromFile = try await client.setCredential(
            server: "home", credentialProtocol: .imap, host: nil, port: nil, username: nil, password: nil, security: nil)
        XCTAssertEqual(fromFile.host, "imap.home.invalid")
        XCTAssertEqual(try CredentialStore(store: daemon.secrets).fullCredentials(forLabel: "home")?.password, "home-secret")

        // Listing never returns a secret.
        let listed = try await client.listCredentials(credentialProtocol: nil)
        XCTAssertEqual(
            listed.filter { $0.fromConfigFile != true }.map { "\($0.server)/\($0.credentialProtocol)" },
            ["home/imap", "work/imap", "work/smtp"])
        // The file's logins are listed too, marked, while their passwords are still in it (#73).
        XCTAssertEqual(
            listed.filter { $0.fromConfigFile == true }.map { "\($0.server)/\($0.credentialProtocol)" },
            ["home/imap", "work/imap"])
        let json = String(decoding: try JSONEncoder().encode(listed), as: UTF8.self)
        for secret in ["old-secret", "new-secret", "smtp-secret", "home-secret"] {
            XCTAssertFalse(json.contains(secret), "the listing contains \(secret)")
        }
        let onlySMTP = try await client.listCredentials(credentialProtocol: .smtp).filter { $0.fromConfigFile != true }
        XCTAssertEqual(onlySMTP.map(\.server), ["work"])

        // Deleting the stored login falls back to the file's again.
        _ = try await client.deleteCredential(server: "work", credentialProtocol: .imap)
        let reverted = try await daemon.server.connectionManager.resolveCredentials(forServer: "work")
        XCTAssertEqual(reverted.password, "old-secret")
        await assertThrows(
            try await client.deleteCredential(server: "work", credentialProtocol: .imap),
            containing: "No credential found")
    }

    func testAnAdminGroupMemberMustGiveThePassword() async throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root may read ~/.post.json itself")
        // The daemon pretends to run as another user, whose ~/.post.json a member cannot read.
        let daemon = try await startDaemon(
            configurationJSON: Self.twoServers,
            policy: ManagementAccessPolicy(ownerUID: me &+ 4242, adminGroupID: UInt32(getegid())))
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        // Filled in, the file's password would go to whatever host the member names.
        for host in ["evil.invalid", nil] {
            await assertThrows(
                try await client.setCredential(
                    server: "work", credentialProtocol: .imap, host: host, port: nil, username: nil,
                    password: nil, security: nil),
                containing: "only for its own user and root")
        }
        XCTAssertTrue(try CredentialStore(store: daemon.secrets).list().isEmpty, "nothing was stored")
        // So the CLI is told that there is none to fill in, and asks for it.
        let defaults = try await client.credentialDefaults(server: "work", credentialProtocol: .imap)
        XCTAssertFalse(defaults.hasPassword)
        XCTAssertEqual(defaults.host, "imap.work.invalid")

        _ = try await client.setCredential(
            server: "work", credentialProtocol: .imap, host: nil, port: nil, username: nil,
            password: "given-secret", security: nil)
        XCTAssertEqual(try CredentialStore(store: daemon.secrets).fullCredentials(forLabel: "work")?.password, "given-secret")
    }

    func testDaemonWithoutServersTakesTheFirstLogin() async throws {
        // No configuration file and no stored login: the daemon still starts.
        let daemon = try await startDaemon()
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let empty = try await client.listServers()
        XCTAssertTrue(empty.isEmpty)
        await assertThrows(
            try await client.setCredential(
                server: "fresh", credentialProtocol: .imap, host: "imap.fresh.invalid", port: nil, username: "u",
                password: nil, security: nil),
            containing: "No password given")

        _ = try await client.setCredential(
            server: "fresh", credentialProtocol: .imap, host: "imap.fresh.invalid", port: nil, username: "u",
            password: "pw", security: nil)
        _ = try await client.setCredential(
            server: "second", credentialProtocol: .imap, host: "imap.second.invalid", port: nil, username: "u2",
            password: "pw2", security: nil)
        let servers = try await client.listServers()
        XCTAssertEqual(servers.map(\.id), ["fresh", "second"], "servers with a stored login appear at once")
        XCTAssertEqual(servers.first?.port, 993)

        _ = try await client.deleteCredential(server: "fresh", credentialProtocol: .imap)
        let left = try await client.listServers().map(\.id)
        XCTAssertEqual(left, ["second"], "and go when it is deleted")
    }

    func testUnknownServerIsRefusedWhenTheFileListsServers() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        await assertThrows(
            try await client.setCredential(
                server: "wrok", credentialProtocol: .imap, host: "h", port: nil, username: "u", password: "p", security: nil),
            containing: "Unknown server ID 'wrok'")
        await assertThrows(
            try await client.setCredential(
                server: "work", credentialProtocol: .imap, host: "h", port: nil, username: "u", password: "p", security: "ssl"),
            containing: "Invalid security")
    }

    func testOAuthCredentialStoredThroughTheDaemon() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let expiry = Date(timeIntervalSince1970: 2_000_000_000)
        let stored = try await client.storeOAuthCredential(
            server: "work", host: "imap.gmail.com", port: 993, email: "me@gmail.com", clientID: "client-id",
            clientSecret: "client-secret-value", accessToken: "access-token-value", refreshToken: "refresh-token-value",
            expiresAt: expiry, tokenEndpoint: URL(string: "https://oauth2.example.invalid/token")!,
            smtpHost: "smtp.gmail.com", smtpPort: 465)
        XCTAssertTrue(stored.isOAuth)
        XCTAssertEqual(stored.username, "me@gmail.com")

        let resolved = try await daemon.server.connectionManager.resolveCredentials(forServer: "work")
        XCTAssertEqual(resolved.authentication, .xoauth2(OAuthCredentialKey(label: "work", service: .imap)))
        let saved = try CredentialStore(store: daemon.secrets).oauthCredentials(forLabel: "work")?.oauth
        XCTAssertEqual(saved?.refreshToken, "refresh-token-value")
        XCTAssertEqual(saved?.expiresAt, expiry)
        XCTAssertEqual(saved?.smtpHost, "smtp.gmail.com")

        let listed = try await client.listCredentials(credentialProtocol: .imap)
        XCTAssertEqual(listed.first { $0.server == "work" }?.isOAuth, true)
        let json = String(decoding: try JSONEncoder().encode(listed), as: UTF8.self)
        for secret in ["client-secret-value", "access-token-value", "refresh-token-value"] {
            XCTAssertFalse(json.contains(secret), "the listing contains \(secret)")
        }
    }

    // MARK: - The CLI's way in

    func testManagementClientReportsAMissingDaemon() async throws {
        let folder = try makeShortTemporaryFolder()
        let path = folder + "/postd.sock"
        do {
            _ = try await PostProxy.withManagementClient(socketPath: path) { client in
                try await client.listAPIKeys()
            }
            XCTFail("there is no daemon")
        } catch {
            XCTAssertEqual(error as? DaemonSocketError, .socketMissing(path: path))
            XCTAssertTrue(error.localizedDescription.contains("post daemon start"), error.localizedDescription)
        }
    }

    func testManagementClientReportsASocketNobodyListensOn() async throws {
        let folder = try makeShortTemporaryFolder()
        let path = folder + "/postd.sock"
        try makeUnlistenedSocket(at: path)
        do {
            _ = try await PostProxy.withManagementClient(socketPath: path) { client in
                try await client.listAPIKeys()
            }
            XCTFail("nobody listens")
        } catch let error as DaemonConnectionError {
            XCTAssertTrue(error.localizedDescription.contains("post daemon start"), error.localizedDescription)
        }
    }

    func testManagementClientRefusesSomethingElseAtTheSocketPath() async throws {
        let folder = try makeShortTemporaryFolder()
        let path = folder + "/postd.sock"
        FileManager.default.createFile(atPath: path, contents: Data())
        do {
            _ = try await PostProxy.withManagementClient(socketPath: path) { client in
                try await client.listAPIKeys()
            }
            XCTFail("a regular file is not the daemon")
        } catch {
            XCTAssertEqual(error as? DaemonSocketError, .notASocket(path: path))
        }
    }

    func testManagementClientWorksEndToEnd() async throws {
        let daemon = try await startDaemon(configurationJSON: Self.twoServers)
        let key = try await PostProxy.withManagementClient(socketPath: daemon.socketPath) { client in
            try await client.createAPIKey(servers: ["work"], scopes: ["smtp"])
        }
        XCTAssertEqual(try APIKeyStore(store: daemon.secrets).listKeys().map(\.token), [try XCTUnwrap(key.token)])
    }
}

/// `Sources/post` must not reach the secret store: only the daemon reads and writes secrets (#71).
final class CLISecretAccessTests: XCTestCase {
    func testCLISourcesDoNotTouchTheSecretStore() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // PostCLITests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // package root
            .appendingPathComponent("Sources/post", isDirectory: true)
        let forbidden = [
            "APIKeyStore",          // API keys
            "AdminKeyStore",        // admin keys of remote admin (#82)
            "CredentialStore",      // CredentialStore, KeychainCredentialStore, OAuthCredentialStore
            "SecretStore",          // SecretStore(s), KeychainSecretStore, FileSecretStore, InMemorySecretStore
            "SecretItem",
            "PostConfiguration.load(",   // merges the stored logins in
            "resolveCredentials(",
            "resolveSMTPCredentials(",
        ]

        guard let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil) else {
            return XCTFail("cannot read \(sources.path)")
        }
        var scanned = 0
        var findings: [String] = []
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                for name in forbidden where line.contains(name) {
                    findings.append("\(file.lastPathComponent):\(number + 1): \(name)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 20, "the scan found the CLI's sources")
        XCTAssertEqual(findings, [], "the CLI reaches the secret store directly")
    }
}

extension DaemonManagementTests {
    func testManagementConnectorUsesVerifiedSettingsSnapshot() async throws {
        let daemon = try await startDaemon()
        let file = URL(fileURLWithPath: try makeShortTemporaryFolder() + "/client.json")
        try JSONEncoder().encode(ClientSocketSettingsForTest(socketPath: daemon.socketPath, socketOwner: String(geteuid()))).write(to: file)
        let result = try await PostProxy.withManagementClient(configurationFile: file, beforeConnect: { _ in
            try Data(#"{"socketPath":"/absent/s","socketOwner":0}"#.utf8).write(to: file, options: .atomic)
        }) { client in try await client.listAPIKeys() }
        XCTAssertTrue(result.isEmpty)
    }

    private struct ClientSocketSettingsForTest: Encodable {
        let socketPath: String
        let socketOwner: String?
    }

    func testManagementConnectorRejectsUntrustedPathsBeforeSending() async throws {
        let directory = try makeShortTemporaryFolder()
        let path = directory + "/s"
        let listener = try SocketConnectionProbe(path: path)
        let file = URL(fileURLWithPath: try makeShortTemporaryFolder() + "/client.json")
        try Data("{}".utf8).write(to: file)
        for pin in [nil, String(geteuid())] as [String?] {
            try JSONEncoder().encode(ClientSocketSettingsForTest(socketPath: path, socketOwner: pin)).write(to: file)
            XCTAssertEqual(chmod(directory, 0o777), 0)
            defer { _ = chmod(directory, 0o700) }
            var connected = false
            var sent = false
            do {
                _ = try await PostProxy.withManagementClient(configurationFile: file, beforeConnect: { _ in connected = true }) { client in
                    sent = true
                    return try await client.createAPIKey(servers: [], scopes: nil)
                }
                XCTFail("unsafe path was accepted")
            } catch { XCTAssertTrue(error is DaemonSocketError, "\(error)") }
            XCTAssertFalse(connected)
            XCTAssertFalse(sent)
            XCTAssertFalse(try listener.receivedConnection(), "the listener received no protocol or secret bytes")
        }
    }
}


extension DaemonManagementTests {
    func testEndpointReplacementImmediatelyBeforeProductionConnect() async throws {
        for pin in [nil, String(geteuid())] as [String?] {
            let directory = try makeShortTemporaryFolder()
            let path = directory + "/s"
            let listener = try SocketConnectionProbe(path: path)
            let file = URL(fileURLWithPath: directory + "/client.json")
            try JSONEncoder().encode(ClientSocketSettingsForTest(socketPath: path, socketOwner: pin)).write(to: file)
            do {
                _ = try await PostProxy.withManagementClient(configurationFile: file, beforeConnect: { _ in
                    XCTAssertEqual(unlink(path), 0)
                    XCTAssertEqual(symlink("/dev/null", path), 0)
                }) { client in try await client.listAPIKeys() }
                XCTFail("replaced endpoint")
            } catch { XCTAssertTrue(error is DaemonSocketError, "\(error)") }
            XCTAssertFalse(try listener.receivedConnection())
        }
    }
}
