#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging
import SwiftMCP
import XCTest
@testable import PostServer
@testable import post

/// Remote admin (#82): admin keys, the one management check for socket peers and admin keys
/// over HTTPS through a trusted proxy, the rate limit, the audit log, and what a remote admin
/// never gets (API key tokens, a password filled in from ~/.post.json).
///
/// Every test keeps its secrets in an `InMemorySecretStore` and its configuration in a
/// temporary file; none touches the Keychain or `~/.post.json`.
final class RemoteAdminTests: XCTestCase {
    private var cleanup: [String] = []
    private var transports: [any Transport] = []
    private var servers: [PostServer] = []

    override func tearDown() async throws {
        for transport in transports {
            try? await transport.stop()
        }
        transports = []
        for server in servers {
            await server.shutdown()
        }
        servers = []
        for path in cleanup {
            try? FileManager.default.removeItem(atPath: path)
        }
        cleanup = []
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private static let twoServers = """
        {"servers": {
          "work": {"credentials": {"host": "imap.work.invalid", "port": 993, "username": "me@work", "password": "old-secret"},
                   "smtp": {"credentials": {"host": "smtp.work.invalid", "port": 465, "username": "me@work", "password": "smtp-file-secret"}}},
          "home": {"credentials": {"host": "imap.home.invalid", "port": 993, "username": "me@home", "password": "home-secret"}}
        }}
        """

    private let laptop = AdminKeyInfo(id: "admin-0123456789ab", label: "laptop", createdAt: "2026-12-24T00:00:00Z")

    private func policy(remoteAdmin: Bool = true, proxies: [String] = ["127.0.0.1", "10.0.0.0/8"]) throws -> ManagementAccessPolicy {
        ManagementAccessPolicy(
            ownerUID: UInt32(geteuid()), remoteAdmin: remoteAdmin,
            trustedProxies: try ManagementAccessPolicy.resolveTrustedProxies(proxies))
    }

    /// A request as a trusted proxy forwards it over HTTPS.
    private func viaProxy(
        peer: String = "127.0.0.1", proto: String? = "https", client: String? = "203.0.113.7",
        key: AdminKeyInfo?, presentedToken: Bool = true
    ) -> ManagementCaller {
        .http(RemoteManagementRequest(
            peerAddress: peer, forwardedProto: proto, forwardedFor: client, adminKey: key,
            presentedToken: presentedToken))
    }

    private func makeServer(
        configurationJSON: String? = twoServers,
        secrets: InMemorySecretStore = InMemorySecretStore(),
        policy: ManagementAccessPolicy,
        audit: CapturedLog = CapturedLog()
    ) async throws -> PostServer {
        let folder = try makeShortTemporaryFolder()
        let configurationFile = URL(fileURLWithPath: folder).appendingPathComponent("post.json")
        if let configurationJSON {
            try Data(configurationJSON.utf8).write(to: configurationFile)
        }
        let configuration = try PostServer.loadDaemonConfiguration(from: configurationFile, secretStore: secrets)
        let server = PostServer(
            configuration: configuration, secretStore: secrets,
            configurationFile: configurationFile, managementAccess: policy, auditLogger: audit.logger)
        _ = try await server.primeAPIKeyScopes()
        servers.append(server)
        return server
    }

    /// The server on a real Unix socket, for the CLI's own way in.
    private func startSocket(for server: PostServer) async throws -> String {
        let socketPath = try makeShortTemporaryFolder() + "/postd.sock"
        let transport = UnixSocketTransport(server: server, path: socketPath)
        try await transport.start()
        transports.append(transport)
        return socketPath
    }

    /// The server on a real HTTP port on loopback, set up by the daemon's own code: `gated` as
    /// with `remoteAdmin`, else as without.
    private func startHTTP(for server: PostServer, gated: Bool) async throws -> URL {
        let transport = PostDaemon.Start.httpTransport(server: server, host: "127.0.0.1", port: 0, remoteAdmin: gated)
        try await transport.start()
        transports.append(transport)
        return URL(string: "http://127.0.0.1:\(transport.port)/mcp")!
    }

    private func httpClient(_ url: URL, token: String?) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    /// A client that sends its key only in the `Authorization` header, as MCP clients other
    /// than SwiftMCP's do.
    private func bearerClient(
        _ url: URL, key: String, era: MCPClientEraPreference, headers: [String: String] = [:]
    ) async throws -> (MCPServerProxy, PostProxy) {
        let headers = headers.merging(["Authorization": "Bearer \(key)"]) { _, authorization in authorization }
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url, headers: headers)))
        await proxy.setEraPreference(era)
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    private func makeShortTemporaryFolder() throws -> String {
        var template = Array("/tmp/postremote.XXXXXX".utf8CString)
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

    private func assertRefused(
        _ policy: ManagementAccessPolicy, _ caller: ManagementCaller, socketOnly: Bool = false,
        with expected: ManagementAccessError, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try policy.authorize(caller, socketOnly: socketOnly), file: file, line: line) { error in
            XCTAssertEqual(error as? ManagementAccessError, expected, file: file, line: line)
        }
    }

    // MARK: - The policy

    func testAdminKeyOverHTTPSThroughATrustedProxyIsAdmitted() throws {
        let policy = try policy()
        // The client is the last X-Forwarded-For entry: the one the trusted proxy added.
        XCTAssertEqual(
            try policy.authorize(viaProxy(client: "198.51.100.1, 203.0.113.7", key: laptop)),
            .remote(adminKeyID: laptop.id, label: "laptop", clientAddress: "203.0.113.7"))
        // An IPv4 proxy as an IPv6 listener reports it, and one from a CIDR range.
        XCTAssertNoThrow(try policy.authorize(viaProxy(peer: "::ffff:127.0.0.1", key: laptop)))
        XCTAssertNoThrow(try policy.authorize(viaProxy(peer: "10.20.30.40", key: laptop)))
        // Without X-Forwarded-For the proxy's own address stands in.
        XCTAssertEqual(
            try policy.authorize(viaProxy(client: nil, key: laptop)),
            .remote(adminKeyID: laptop.id, label: "laptop", clientAddress: "127.0.0.1"))
        XCTAssertEqual(try policy.authorize(viaProxy(proto: "HTTPS", key: laptop)).isRemote, true)
    }

    func testAnAdminKeyIsRefusedOverPlainHTTP() throws {
        let policy = try policy()
        assertRefused(policy, viaProxy(proto: "http", key: laptop), with: .httpsRequired)
        assertRefused(policy, viaProxy(proto: nil, key: laptop), with: .httpsRequired)
        // One plain hop in a chain of proxies is plain HTTP too.
        assertRefused(policy, viaProxy(proto: "https, http", key: laptop), with: .httpsRequired)
        // Anyone can send X-Forwarded-Proto: from a peer that is no trusted proxy it is ignored,
        // and so is its X-Forwarded-For.
        let spoofed = RemoteManagementRequest(
            peerAddress: "192.0.2.10", forwardedProto: "https", forwardedFor: "127.0.0.1", adminKey: laptop,
            presentedToken: true)
        assertRefused(policy, .http(spoofed), with: .httpsRequired)
        XCTAssertEqual(policy.clientAddress(of: spoofed), "192.0.2.10")
        // A transport that reports nothing about the request cannot be told from plain HTTP.
        assertRefused(policy, .http(RemoteManagementRequest(adminKey: laptop, presentedToken: true)), with: .requestOriginUnknown)
    }

    func testWithRemoteAdminOffHTTPCallersAreRefusedEvenWithAnAdminKey() throws {
        let off = try policy(remoteAdmin: false)
        assertRefused(off, viaProxy(key: laptop), with: .remoteAdminOff)
        assertRefused(off, viaProxy(key: laptop), socketOnly: true, with: .remoteAdminOff)
        XCTAssertFalse(ManagementAccessPolicy().remoteAdmin, "off by default")
    }

    func testAPIKeysAndMissingKeysNeverGrantManagement() throws {
        let policy = try policy()
        // An API key's token, an unknown token and no token: none is an admin key.
        assertRefused(policy, viaProxy(key: nil, presentedToken: true), with: .adminKeyRequired)
        assertRefused(policy, viaProxy(key: nil, presentedToken: false), with: .adminKeyRequired)
    }

    func testAdminKeysAndImportStaySocketOnly() throws {
        let policy = try policy()
        assertRefused(policy, viaProxy(key: laptop), socketOnly: true, with: .socketOnly)
        XCTAssertEqual(
            try policy.authorize(.socket(PeerCredentials(uid: UInt32(geteuid()), gid: 20, pid: 1)), socketOnly: true),
            .socket(PeerCredentials(uid: UInt32(geteuid()), gid: 20, pid: 1)))
    }

    func testOtherTransportsAndStrangersOverTheSocketAreRefused() throws {
        let policy = try policy()
        assertRefused(policy, .other, with: .notOverSocket)
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root is always allowed")
        assertRefused(policy, .socket(PeerCredentials(uid: me &+ 4242, gid: 4242, pid: 1)), with: .notPermitted(uid: me &+ 4242, gid: 4242))
    }

    func testTrustedProxyRanges() throws {
        let loopback = try XCTUnwrap(IPAddressRange("127.0.0.1"))
        XCTAssertTrue(loopback.contains("127.0.0.1"))
        XCTAssertTrue(loopback.contains("::ffff:127.0.0.1"))
        XCTAssertFalse(loopback.contains("127.0.0.2"))
        XCTAssertFalse(loopback.contains("::1"))
        XCTAssertFalse(loopback.contains("not an address"))

        let private10 = try XCTUnwrap(IPAddressRange("10.0.0.0/8"))
        XCTAssertTrue(private10.contains("10.255.0.1"))
        XCTAssertFalse(private10.contains("11.0.0.1"))
        let docker = try XCTUnwrap(IPAddressRange("172.16.0.0/12"))
        XCTAssertTrue(docker.contains("172.17.0.2"))
        XCTAssertFalse(docker.contains("172.32.0.1"))

        XCTAssertTrue(try XCTUnwrap(IPAddressRange("::1")).contains("[::1]"))
        XCTAssertTrue(try XCTUnwrap(IPAddressRange("fd00::/8")).contains("fd12:3456::1"))
        XCTAssertTrue(try XCTUnwrap(IPAddressRange("fe80::/10")).contains("fe80::1%en0"))
        XCTAssertTrue(try XCTUnwrap(IPAddressRange("0.0.0.0/0")).contains("198.51.100.1"))

        for invalid in ["", "nope", "10.0.0.0/33", "::1/129", "1.2.3.4/x", "1.2.3.4/"] {
            XCTAssertNil(IPAddressRange(invalid), invalid)
        }
        XCTAssertThrowsError(try ManagementAccessPolicy.resolveTrustedProxies(["127.0.0.1", "proxy.local"])) { error in
            XCTAssertEqual(error as? ManagementAccessError, .invalidTrustedProxy("proxy.local"))
        }
    }

    // MARK: - Rate limit

    func testRepeatedFailuresLockTheAddressOutForAWhile() {
        var limiter = AdminAuthenticationLimiter(maxFailures: 3, window: 60, lockout: 300)
        let start = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(limiter.recordFailure("203.0.113.7", now: start))
        XCTAssertNil(limiter.recordFailure("203.0.113.7", now: start.addingTimeInterval(1)))
        let until = limiter.recordFailure("203.0.113.7", now: start.addingTimeInterval(2))
        XCTAssertEqual(until, start.addingTimeInterval(302))

        XCTAssertNotNil(limiter.lockedUntil("203.0.113.7", now: start.addingTimeInterval(100)))
        XCTAssertNil(limiter.lockedUntil("203.0.113.8", now: start.addingTimeInterval(100)), "another address")
        XCTAssertNil(limiter.lockedUntil("203.0.113.7", now: start.addingTimeInterval(303)), "the lockout ends")

        // Failures further apart than the window do not add up, and a success clears them.
        var spread = AdminAuthenticationLimiter(maxFailures: 3, window: 60, lockout: 300)
        XCTAssertNil(spread.recordFailure("a", now: start))
        XCTAssertNil(spread.recordFailure("a", now: start.addingTimeInterval(61)))
        XCTAssertNil(spread.recordFailure("a", now: start.addingTimeInterval(122)))
        XCTAssertNil(spread.recordFailure("a", now: start.addingTimeInterval(123)))
        spread.recordSuccess("a")
        XCTAssertNil(spread.recordFailure("a", now: start.addingTimeInterval(124)))
        XCTAssertNil(spread.lockedUntil("a", now: start.addingTimeInterval(124)))
    }

    func testFailedAdminKeysLockTheClientOutEvenWithAValidKey() async throws {
        let secrets = InMemorySecretStore()
        let made = try AdminKeyStore(store: secrets).create(label: "laptop")
        let server = try await makeServer(secrets: secrets, policy: try policy())
        let found = await server.adminKey(forToken: made.key)
        let valid = try XCTUnwrap(found)
        let action = ManagementAction("listCredentials")
        let start = Date()

        for attempt in 0..<5 {
            await assertThrows(
                try await server.authorizeManagement(action, caller: viaProxy(key: nil), now: start.addingTimeInterval(Double(attempt))),
                containing: "needs an admin key")
        }
        // Locked out now, the valid key included…
        await assertThrows(
            try await server.authorizeManagement(action, caller: viaProxy(key: valid), now: start.addingTimeInterval(10)),
            containing: "Too many failed admin key attempts")
        // …but only that client, and only for a while.
        let other = try await server.authorizeManagement(
            action, caller: viaProxy(client: "203.0.113.8", key: valid), now: start.addingTimeInterval(10))
        XCTAssertEqual(other, .remote(adminKeyID: made.record.id, label: "laptop", clientAddress: "203.0.113.8"))
        let later = try await server.authorizeManagement(action, caller: viaProxy(key: valid), now: start.addingTimeInterval(16 * 60))
        XCTAssertTrue(later.isRemote)

        // Plain HTTP and socket-only refusals are not guesses at a key: they never lock anyone out.
        for attempt in 0..<10 {
            await assertThrows(
                try await server.authorizeManagement(
                    action, caller: viaProxy(proto: "http", client: "203.0.113.9", key: nil),
                    now: start.addingTimeInterval(Double(20 * 60 + attempt))),
                containing: "needs HTTPS")
        }
        let admitted = try await server.authorizeManagement(
            action, caller: viaProxy(client: "203.0.113.9", key: valid), now: start.addingTimeInterval(21 * 60))
        XCTAssertTrue(admitted.isRemote)
    }

    // MARK: - What a remote admin never gets

    func testARemoteAdminGetsNoAPIKeyTokens() async throws {
        let secrets = InMemorySecretStore()
        let keys = APIKeyStore(store: secrets)
        let first = try keys.createKey(allowedServerIDs: ["work"])
        let second = try keys.createKey(allowedServerIDs: ["home"], scopes: ["imap", "smtp"])
        let server = try await makeServer(secrets: secrets, policy: try policy())

        let remote = try await server.listAPIKeysNow(grant: .remote(adminKeyID: laptop.id, label: nil, clientAddress: "203.0.113.7"))
        XCTAssertEqual(remote.map(\.token), [nil, nil])
        XCTAssertEqual(
            Set(remote.map(\.id)),
            [APIKeyStore.keyID(forToken: first.token), APIKeyStore.keyID(forToken: second.token)])
        let json = String(decoding: try JSONEncoder().encode(remote), as: UTF8.self)
        XCTAssertFalse(json.contains(first.token) || json.contains(second.token), json)

        // Over the socket the listing is as it was, tokens included.
        let local = try await server.listAPIKeysNow(grant: .socket(PeerCredentials(uid: UInt32(geteuid()), gid: 20, pid: 1)))
        XCTAssertEqual(Set(local.compactMap(\.token)), [first.token, second.token])

        // A daemon that predates the IDs leaves them out; its answer still decodes.
        let old = #"{"token": "\#(first.token)", "servers": ["work"], "scopes": ["imap"], "createdAt": "2026-12-24T00:00:00Z"}"#
        let decoded = try JSONDecoder().decode(APIKeyInfo.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.token, first.token)
        XCTAssertEqual(decoded.id, APIKeyStore.keyID(forToken: first.token))

        // A key's ID is enough to delete it.
        _ = try await server.deleteAPIKeyNow(token: nil, id: APIKeyStore.keyID(forToken: first.token))
        XCTAssertEqual(try keys.listKeys().map(\.token), [second.token])
        await assertThrows(try await server.deleteAPIKeyNow(token: nil, id: "key-000000000000"), containing: "No API key with ID")
        await assertThrows(try await server.deleteAPIKeyNow(token: nil, id: second.token), containing: "has the form key-…")
        await assertThrows(try await server.deleteAPIKeyNow(token: second.token, id: "key-1"), containing: "not both")
        await assertThrows(try await server.deleteAPIKeyNow(token: nil, id: nil), containing: "by its token or by its ID")
    }

    func testARemoteAdminMustGiveThePassword() async throws {
        let secrets = InMemorySecretStore()
        let server = try await makeServer(secrets: secrets, policy: try policy())
        let remote = ManagementGrant.remote(adminKeyID: laptop.id, label: nil, clientAddress: "203.0.113.7")

        // ~/.post.json has a password for both logins of "work": it must not go to a host of the
        // caller's choosing, so a remote call gives its own.
        for proto in CredentialProtocol.allCases {
            await assertThrows(
                try await server.setCredentialNow(
                    server: "work", credentialProtocol: proto, host: "evil.invalid", port: nil, username: nil,
                    password: nil, security: nil, grant: remote),
                containing: "A remote admin gives the password itself")
            await assertThrows(
                try await server.setCredentialNow(
                    server: "work", credentialProtocol: proto, host: nil, port: nil, username: nil,
                    password: "   ", security: nil, grant: remote),
                containing: "A remote admin gives the password itself")
        }
        XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
        // So its client is told there is none to fill in, and asks for it.
        let defaults = try await server.credentialDefaultsNow(server: "work", credentialProtocol: .imap, grant: remote)
        XCTAssertFalse(defaults.hasPassword)
        XCTAssertEqual(defaults.host, "imap.work.invalid")

        _ = try await server.setCredentialNow(
            server: "work", credentialProtocol: .imap, host: "imap.new.invalid", port: nil, username: nil,
            password: "given-secret", security: nil, grant: remote)
        XCTAssertEqual(try CredentialStore(store: secrets).fullCredentials(forLabel: "work")?.password, "given-secret")

        // Over the socket the file's password is still filled in, as before.
        _ = try await server.setCredentialNow(
            server: "home", credentialProtocol: .imap, host: nil, port: nil, username: nil, password: nil,
            security: nil, grant: .socket(PeerCredentials(uid: UInt32(geteuid()), gid: 20, pid: 1)))
        XCTAssertEqual(try CredentialStore(store: secrets).fullCredentials(forLabel: "home")?.password, "home-secret")
    }

    // MARK: - Admin keys

    func testAdminKeysAreMadeOverTheSocketAndStoredOnlyAsAHash() async throws {
        let secrets = InMemorySecretStore()
        let server = try await makeServer(secrets: secrets, policy: try policy())
        let socketPath = try await startSocket(for: server)

        let made = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            try await client.createAdminKey(label: "laptop")
        }
        XCTAssertTrue(made.key.hasPrefix("post-admin-"), made.key)
        XCTAssertTrue(made.id.hasPrefix("admin-"), made.id)
        XCTAssertEqual(made.label, "laptop")

        // Listings never carry the key, and the store keeps only its hash.
        let listed = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            try await client.listAdminKeys()
        }
        XCTAssertEqual(listed.map(\.id), [made.id])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(listed), as: UTF8.self).contains(made.key))
        let stored = try XCTUnwrap(try secrets.read(.apiKey, account: made.id))
        let record = String(decoding: stored.data, as: UTF8.self)
        XCTAssertFalse(record.contains(made.key), record)
        XCTAssertTrue(record.contains(KeyDigest.sha256Hex(made.key)), record)
        // A Post that predates admin keys reads the record as an API key's, fails and skips it.
        XCTAssertThrowsError(try JSONDecoder().decode(APIKeyStore.APIKeyRecord.self, from: stored.data))

        // An admin key is no API key: it is not listed as one, grants no mail access, and does
        // not make keys required for anyone else.
        let apiKeys = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            try await client.listAPIKeys()
        }
        XCTAssertTrue(apiKeys.isEmpty)
        XCTAssertTrue(try APIKeyStore(store: secrets).listKeys().isEmpty)
        let open = MCPServerProxy(config: .stdioHandles(server: server))
        try await open.connect()
        defer { Task { await open.disconnect() } }
        let visible = try await PostProxy(proxy: open).listServers().map(\.id)
        XCTAssertEqual(visible, ["home", "work"])
        let withAdminKey = MCPServerProxy(config: .stdioHandles(server: server))
        await withAdminKey.setMeta(["accessToken": .string(made.key)])
        try await withAdminKey.connect()
        defer { Task { await withAdminKey.disconnect() } }
        await assertThrows(try await PostProxy(proxy: withAdminKey).listServers(), containing: "Invalid API key")

        // Recognized from the next request on, and refused once deleted.
        let recognized = await server.adminKey(forToken: made.key)
        XCTAssertEqual(recognized?.id, made.id)
        let altered = await server.adminKey(forToken: made.key + "x")
        XCTAssertNil(altered)
        _ = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            try await client.deleteAdminKey(id: made.id)
        }
        let deleted = await server.adminKey(forToken: made.key)
        XCTAssertNil(deleted)
        XCTAssertTrue(try AdminKeyStore(store: secrets).list().isEmpty)

        // Never made by anyone not over the socket.
        await assertThrows(try await server.createAdminKey(label: nil), containing: "only available to local callers")
        await assertThrows(try await PostProxy(proxy: open).createAdminKey(label: nil), containing: "only available to local callers")
        XCTAssertTrue(try AdminKeyStore(store: secrets).list().isEmpty)
    }

    // MARK: - Over real HTTP

    /// Every management tool, called through `client` the way an HTTP caller would.
    private func callEveryManagementTool(_ client: PostProxy, refusedWith fragment: String) async {
        await assertThrows(try await client.createAPIKey(servers: ["work"], scopes: nil), containing: fragment)
        await assertThrows(try await client.listAPIKeys(), containing: fragment)
        await assertThrows(try await client.deleteAPIKey(token: nil, id: "key-000000000000"), containing: fragment)
        await assertThrows(try await client.credentialDefaults(server: "work", credentialProtocol: .imap), containing: fragment)
        await assertThrows(
            try await client.setCredential(
                server: "work", credentialProtocol: .imap, host: "evil.invalid", port: 993, username: "x",
                password: "y", security: nil),
            containing: fragment)
        await assertThrows(
            try await client.storeOAuthCredential(
                server: "work", host: "evil.invalid", port: 993, email: "x@y", clientID: "c", clientSecret: nil,
                accessToken: "a", refreshToken: "r", expiresAt: nil,
                tokenEndpoint: URL(string: "https://evil.invalid/token")!, smtpHost: nil, smtpPort: nil),
            containing: fragment)
        await assertThrows(try await client.deleteCredential(server: "work", credentialProtocol: .imap), containing: fragment)
        await assertThrows(try await client.listCredentials(credentialProtocol: nil), containing: fragment)
    }

    func testWithRemoteAdminOffHTTPRefusesEveryManagementToolEvenToAnAdminKey() async throws {
        let secrets = InMemorySecretStore()
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"], scopes: ["imap", "smtp"])
        let server = try await makeServer(secrets: secrets, policy: try policy(remoteAdmin: false))
        let url = try await startHTTP(for: server, gated: false)

        for token in [admin.key, scoped.token] {
            let (proxy, client) = try await httpClient(url, token: token)
            await callEveryManagementTool(client, refusedWith: "over HTTP is off")
            await assertThrows(try await client.createAdminKey(label: nil), containing: "over HTTP is off")
            await proxy.disconnect()
        }
        XCTAssertEqual(try APIKeyStore(store: secrets).listKeys().map(\.token), [scoped.token], "nothing changed")
        XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
    }

    func testWithRemoteAdminOnPlainHTTPIsRefusedToAdminKeysAndAPIKeys() async throws {
        let secrets = InMemorySecretStore()
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"], scopes: ["imap", "smtp"])
        // The client connects from 127.0.0.1, a trusted proxy here, but sends no
        // X-Forwarded-Proto: https. Its request is plain HTTP.
        let server = try await makeServer(secrets: secrets, policy: try policy(proxies: ["127.0.0.1", "::1"]))
        let url = try await startHTTP(for: server, gated: true)

        for token in [admin.key, scoped.token] {
            let (proxy, client) = try await httpClient(url, token: token)
            await callEveryManagementTool(client, refusedWith: "plain HTTP")
            // Admin keys are made only over the socket, whatever key is sent.
            await assertThrows(try await client.createAdminKey(label: nil), containing: "only available over the daemon's socket")
            await assertThrows(try await client.listAdminKeys(), containing: "only available over the daemon's socket")
            await assertThrows(try await client.importCredentials(server: nil, keepConfig: true), containing: "only available over the daemon's socket")
            await proxy.disconnect()
        }
        XCTAssertEqual(try AdminKeyStore(store: secrets).list().map(\.id), [admin.record.id], "nothing changed")
        XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
    }

    func testWithRemoteAdminTheHTTPPortRefusesRequestsWithoutAValidKey() async throws {
        let secrets = InMemorySecretStore()
        let server = try await makeServer(secrets: secrets, policy: try policy())
        // No API key exists: the other transports need none, the gated HTTP port still does.
        let gated = try await startHTTP(for: server, gated: true)
        await assertThrows(try await httpClient(gated, token: nil), containing: "401")
        await assertThrows(try await httpClient(gated, token: UUID().uuidString.lowercased()), containing: "401")
        XCTAssertEqual(server.authorizeHTTPRequest(token: nil).isAuthorized, false)
        XCTAssertEqual(server.authorizeHTTPRequest(token: "   ").isAuthorized, false)

        // The tools refuse such a request themselves, should one get past the gate.
        let ungated = try await startHTTP(for: server, gated: false)
        let (past, pastClient) = try await httpClient(ungated, token: nil)
        await assertThrows(try await pastClient.listServers(), containing: "API key is required")
        await past.disconnect()

        // Without remote admin nothing changes: no key is needed until one exists.
        let plain = try await makeServer(policy: try policy(remoteAdmin: false))
        let (open, openClient) = try await httpClient(try await startHTTP(for: plain, gated: false), token: nil)
        let openly = try await openClient.listServers().map(\.id)
        XCTAssertEqual(openly, ["home", "work"])
        await open.disconnect()

        // A valid API key passes the gate and reaches the mail tools it may use; an admin key
        // passes it too, but grants no mail access.
        let key = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"])
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        _ = try await server.primeAPIKeyScopes()
        XCTAssertEqual(server.authorizeHTTPRequest(token: key.token).isAuthorized, true)
        XCTAssertEqual(server.authorizeHTTPRequest(token: admin.key).isAuthorized, true)

        let (agent, agentClient) = try await httpClient(gated, token: key.token)
        let scoped = try await agentClient.listServers().map(\.id)
        XCTAssertEqual(scoped, ["work"])
        await agent.disconnect()
        let (remote, remoteClient) = try await httpClient(gated, token: admin.key)
        await assertThrows(try await remoteClient.listServers(), containing: "Invalid API key")
        await remote.disconnect()

        // Deleted keys are refused by the gate from the next request on.
        try APIKeyStore(store: secrets).delete(token: key.token)
        try AdminKeyStore(store: secrets).delete(id: admin.record.id)
        _ = try await server.primeAPIKeyScopes()
        XCTAssertEqual(server.authorizeHTTPRequest(token: key.token).isAuthorized, false)
        XCTAssertEqual(server.authorizeHTTPRequest(token: admin.key).isAuthorized, false)
    }

    /// The headers a TLS-terminating proxy adds to a request it forwards.
    private func forwarded(proto: String = "https", client: String) -> [String: String] {
        ["X-Forwarded-Proto": proto, "X-Forwarded-For": client]
    }

    /// The daemon's real HTTP port, called from 127.0.0.1 as by a proxy there: what the policy
    /// decides on is read from the request, not made up by the test.
    func testAnAdminKeyManagesThroughATrustedProxyThatReportsHTTPS() async throws {
        for era in [MCPClientEraPreference.legacy, .modern] {
            let secrets = InMemorySecretStore()
            let log = CapturedLog()
            let admin = try AdminKeyStore(store: secrets).create(label: "laptop")
            let server = try await makeServer(secrets: secrets, policy: try policy(proxies: ["127.0.0.1"]), audit: log)
            let url = try await startHTTP(for: server, gated: true)
            // The first entry is the client's own claim; the proxy added the last.
            let (proxy, client) = try await bearerClient(
                url, key: admin.key, era: era, headers: forwarded(client: "198.51.100.1, 203.0.113.7"))

            let created = try await client.createAPIKey(servers: ["work"], scopes: ["imap"])
            let token = try XCTUnwrap(created.token, "a new key's token is shown once")
            let listed = try await client.listAPIKeys()
            XCTAssertEqual(listed.map(\.id), [created.id])
            XCTAssertEqual(listed.map(\.token), [nil], "and never again")
            _ = try await client.setCredential(
                server: "work", credentialProtocol: .imap, host: "imap.new.invalid", port: 993, username: "me",
                password: "given-password", security: nil)
            XCTAssertEqual(try CredentialStore(store: secrets).fullCredentials(forLabel: "work")?.password, "given-password")
            let logins = String(decoding: try JSONEncoder().encode(await client.listCredentials(credentialProtocol: nil)), as: UTF8.self)
            XCTAssertTrue(logins.contains("imap.new.invalid"), logins)
            XCTAssertFalse(logins.contains("given-password") || logins.contains("secret"), logins)
            _ = try await client.deleteCredential(server: "work", credentialProtocol: .imap)
            XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty)
            _ = try await client.deleteAPIKey(token: nil, id: created.id)
            XCTAssertTrue(try APIKeyStore(store: secrets).listKeys().isEmpty)

            // Still only over the socket.
            await assertThrows(try await client.createAdminKey(label: nil), containing: "only available over the daemon's socket")
            await assertThrows(try await client.importCredentials(server: nil, keepConfig: true), containing: "only available over the daemon's socket")

            let caller = "admin key \(admin.record.id) (\"laptop\") from \"203.0.113.7\" over HTTPS: "
            for tool in ["createAPIKey", "listAPIKeys", "setCredential", "listCredentials", "deleteCredential", "deleteAPIKey"] {
                XCTAssertTrue(log.entries.contains { $0.message.hasPrefix(caller + tool) }, "\(tool) is not in the audit log")
            }
            for secret in [admin.key, token, "given-password"] {
                XCTAssertFalse(log.entries.contains { $0.message.contains(secret) }, "the audit log contains \(secret)")
            }

            // A deleted admin key is refused at once, on the open connection too.
            try AdminKeyStore(store: secrets).delete(id: admin.record.id)
            _ = try await server.primeAPIKeyScopes()
            await assertThrows(try await client.listCredentials(credentialProtocol: nil), containing: era == .legacy ? "needs an admin key" : "401")
            await proxy.disconnect()
        }
    }

    func testAnAdminKeyIsRefusedOverTheHTTPPortWithoutHTTPSThroughATrustedProxy() async throws {
        // What the proxies are, whether remote admin is on, what the request says, and the refusal.
        let cases: [(proxies: [String], remoteAdmin: Bool, proto: String, refusal: String)] = [
            (["127.0.0.1"], true, "http", "needs HTTPS"),
            (["127.0.0.1"], true, "https, http", "needs HTTPS"),
            (["10.0.0.0/8"], true, "https", "needs HTTPS"),
            ([], true, "https", "needs HTTPS"),
            (["127.0.0.1"], false, "https", "over HTTP is off"),
        ]
        for (proxies, remoteAdmin, proto, refusal) in cases {
            let secrets = InMemorySecretStore()
            let admin = try AdminKeyStore(store: secrets).create(label: nil)
            let server = try await makeServer(secrets: secrets, policy: try policy(remoteAdmin: remoteAdmin, proxies: proxies))
            let url = try await startHTTP(for: server, gated: remoteAdmin)
            let (proxy, client) = try await bearerClient(
                url, key: admin.key, era: .legacy, headers: forwarded(proto: proto, client: "203.0.113.7"))
            await callEveryManagementTool(client, refusedWith: refusal)
            await proxy.disconnect()
            XCTAssertTrue(try APIKeyStore(store: secrets).listKeys().isEmpty, "nothing changed")
            XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
        }
    }

    func testAnAPIKeyIsRefusedForEveryManagementToolOverHTTPS() async throws {
        let secrets = InMemorySecretStore()
        let keys = APIKeyStore(store: secrets)
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        let tokens = [
            try keys.createKey(allowedServerIDs: ["work", "home"]).token,
            try keys.createKey(allowedServerIDs: ["work"], scopes: ["imap", "smtp"]).token,
        ]
        let server = try await makeServer(secrets: secrets, policy: try policy(proxies: ["127.0.0.1"]))
        let url = try await startHTTP(for: server, gated: true)
        for (number, token) in tokens.enumerated() {
            let headers = forwarded(client: "203.0.113.\(number)")
            let (proxy, client) = try await bearerClient(url, key: token, era: .legacy, headers: headers)
            // The first five say that an admin key is needed, the rest that there were too many.
            await callEveryManagementTool(client, refusedWith: "admin key")
            let servers = try await client.listServers()
            XCTAssertFalse(servers.isEmpty, "the lockout is for management only")
            await proxy.disconnect()

            // The real address is locked out, a valid admin key included.
            let (locked, lockedClient) = try await bearerClient(url, key: admin.key, era: .legacy, headers: headers)
            await assertThrows(try await lockedClient.listAPIKeys(), containing: "Too many failed admin key attempts")
            await locked.disconnect()
        }
        XCTAssertEqual(Set(try keys.listKeys().map(\.token)), Set(tokens), "nothing changed")
        XCTAssertTrue(try CredentialStore(store: secrets).list().isEmpty, "nothing was stored")
    }

    /// A wrong admin key never gets as far as a management tool: the port refuses it.
    func testWrongAdminKeysAtTheHTTPPortLockTheirAddressOut() async throws {
        let secrets = InMemorySecretStore()
        let log = CapturedLog()
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        let server = try await makeServer(secrets: secrets, policy: try policy(proxies: ["127.0.0.1"]), audit: log)
        let url = try await startHTTP(for: server, gated: true)

        // Raw requests, so that each is one attempt. Neither a wrong API key nor none counts.
        func attempt(_ token: String?, from address: String) async throws {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            for (name, value) in forwarded(client: address) {
                request.setValue(value, forHTTPHeaderField: name)
            }
            if let token {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        }
        for number in 0..<12 {
            try await attempt("post-admin-\(number)", from: "203.0.113.7")
        }
        for _ in 0..<6 {
            try await attempt("no-admin-key", from: "203.0.113.8")
            try await attempt(nil, from: "203.0.113.8")
        }

        let (locked, lockedClient) = try await bearerClient(
            url, key: admin.key, era: .legacy, headers: forwarded(client: "203.0.113.7"))
        await assertThrows(try await lockedClient.listCredentials(credentialProtocol: nil), containing: "Too many failed admin key attempts")
        await locked.disconnect()
        let (other, otherClient) = try await bearerClient(
            url, key: admin.key, era: .legacy, headers: forwarded(client: "203.0.113.8"))
        _ = try await otherClient.listCredentials(credentialProtocol: nil)
        await other.disconnect()

        let lines = log.entries.map(\.message)
        XCTAssertTrue(lines.contains(#"Refused over HTTP from "203.0.113.7" with an admin key that is not valid."#), "\(lines)")
        XCTAssertEqual(lines.filter { $0.hasPrefix("Admin key attempts from ") }.count, 1, "one line for one lockout: \(lines)")
        XCTAssertFalse(lines.contains { $0.contains("post-admin-") }, "\(lines)")
    }

    func testARevokedKeyGetsNoMailAccessOverTheHTTPPort() async throws {
        let secrets = InMemorySecretStore()
        let admin = try AdminKeyStore(store: secrets).create(label: nil)
        let server = try await makeServer(secrets: secrets, policy: try policy())
        let url = try await startHTTP(for: server, gated: true)

        // The client keeps a session open that carries the key.
        let (open, openClient) = try await bearerClient(url, key: admin.key, era: .legacy)
        defer { Task { await open.disconnect() } }
        await assertThrows(try await openClient.listServers(), containing: "Invalid API key")

        try AdminKeyStore(store: secrets).delete(id: admin.record.id)
        _ = try await server.primeAPIKeyScopes()

        // SwiftMCP admits a token that any open session carries without asking the gate, and
        // then leaves the new session without one. No API key exists, but a request over this
        // port without a key is still refused.
        let (again, againClient) = try await bearerClient(url, key: admin.key, era: .modern)
        defer { Task { await again.disconnect() } }
        await assertThrows(try await againClient.listServers(), containing: "API key is required")
        await assertThrows(try await againClient.listFolders(serverId: "work"), containing: "API key is required")
        await assertThrows(try await againClient.sendDraft(uid: 1, serverId: "work"), containing: "API key is required")
    }

    // MARK: - Settings and the audit log

    func testRemoteAdminSettingsDecodeAndAreOffByDefault() throws {
        let decoder = JSONDecoder()
        let on = try decoder.decode(
            PostConfiguration.self,
            from: Data(#"{"httpPort": 8025, "remoteAdmin": true, "trustedProxies": ["127.0.0.1", "10.0.0.0/8"]}"#.utf8))
        XCTAssertTrue(on.remoteAdmin)
        XCTAssertEqual(on.trustedProxies, ["127.0.0.1", "10.0.0.0/8"])
        XCTAssertTrue(on.replacingServers([:]).remoteAdmin, "kept when the servers change")
        XCTAssertEqual(on.replacingServers([:]).trustedProxies, on.trustedProxies)

        let off = try decoder.decode(PostConfiguration.self, from: Data(#"{"httpPort": 8025}"#.utf8))
        XCTAssertFalse(off.remoteAdmin, "httpPort alone never exposes management")
        XCTAssertEqual(off.trustedProxies, [])

        let folder = try makeShortTemporaryFolder()
        let file = URL(fileURLWithPath: folder).appendingPathComponent("post.json")
        try Data(#"{"servers": {"work": {}}, "remoteAdmin": true, "trustedProxies": ["::1"]}"#.utf8).write(to: file)
        let loaded = try PostConfiguration.load(from: file, credentialStore: CredentialStore(store: InMemorySecretStore()))
        XCTAssertTrue(loaded.remoteAdmin)
        XCTAssertEqual(loaded.trustedProxies, ["::1"])
    }

    /// The line of every management call, over a real socket and over HTTP: who and what, and
    /// none of the passwords, tokens and keys the calls carry or return.
    func testEveryManagementCallIsLoggedWithoutItsSecrets() async throws {
        let secrets = InMemorySecretStore()
        let log = CapturedLog()
        let server = try await makeServer(secrets: secrets, policy: try policy(remoteAdmin: false), audit: log)
        let socketPath = try await startSocket(for: server)
        var forbidden = ["given-password", "client-secret", "access-token", "refresh-token", "old-secret", "home-secret"]

        let (token, adminKey) = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            let key = try await client.createAPIKey(servers: ["work"], scopes: nil)
            let token = try XCTUnwrap(key.token)
            _ = try await client.listAPIKeys()
            // Given as the wrong argument, a token or a key is still not logged.
            await assertThrows(try await client.deleteAPIKey(token: nil, id: token), containing: "has the form key-…")
            _ = try await client.deleteAPIKey(token: token, id: nil)
            _ = try await client.credentialDefaults(server: "work", credentialProtocol: .imap)
            _ = try await client.setCredential(
                server: "work", credentialProtocol: .smtp, host: "smtp.new.invalid", port: 465, username: "me",
                password: "given-password", security: nil)
            _ = try await client.storeOAuthCredential(
                server: "work", host: "imap.new.invalid", port: 993, email: "me@work", clientID: "client",
                clientSecret: "client-secret", accessToken: "access-token", refreshToken: "refresh-token", expiresAt: nil,
                tokenEndpoint: URL(string: "https://oauth.invalid/token")!, smtpHost: nil, smtpPort: nil)
            _ = try await client.listCredentials(credentialProtocol: nil)
            _ = try await client.deleteCredential(server: "work", credentialProtocol: .smtp)
            _ = try await client.importCredentials(server: "home", keepConfig: true)
            let admin = try await client.createAdminKey(label: "laptop")
            _ = try await client.listAdminKeys()
            await assertThrows(try await client.deleteAdminKey(id: admin.key), containing: "not by the key itself")
            _ = try await client.deleteAdminKey(id: admin.id)
            return (token, admin.key)
        }
        forbidden += [token, adminKey]

        let admitted = log.entries
        let caller = "uid=\(geteuid()) "
        for tool in [
            "createAPIKey", "listAPIKeys", "deleteAPIKey", "credentialDefaults", "setCredential", "storeOAuthCredential",
            "listCredentials", "deleteCredential", "importCredentials", "createAdminKey", "listAdminKeys", "deleteAdminKey",
        ] {
            XCTAssertTrue(
                admitted.contains { $0.message.hasPrefix(caller) && $0.message.contains("over the Unix socket: \(tool)") },
                "\(tool) is not in the audit log")
        }

        // A refused call names its tool too, and the address it came from.
        let url = try await startHTTP(for: server, gated: false)
        let (proxy, client) = try await httpClient(url, token: "bearer-of-a-stranger")
        await callEveryManagementTool(client, refusedWith: "over HTTP is off")
        await proxy.disconnect()
        let refused = log.entries.dropFirst(admitted.count)
        XCTAssertEqual(refused.count, 8)
        for entry in refused {
            XCTAssertEqual(entry.level, .warning)
            XCTAssertTrue(entry.message.hasPrefix("Refused over HTTP from \"127.0.0.1\" with a token that is no admin key: "), entry.message)
        }
        forbidden.append("bearer-of-a-stranger")

        for entry in log.entries {
            // `.info` and below are not kept on disk on macOS.
            XCTAssertGreaterThanOrEqual(entry.level, .notice, entry.message)
            for secret in forbidden {
                XCTAssertFalse(entry.message.contains(secret), "the audit log contains \(secret): \(entry.message)")
            }
        }
    }

    func testALongArgumentCannotPushTheCallerOutOfTheLine() async throws {
        let log = CapturedLog()
        let server = try await makeServer(policy: try policy(), audit: log)
        let flood = Array(repeating: String(repeating: "x", count: 5000), count: 50)
        try await server.authorizeManagement(
            ManagementAction("createAPIKey", "servers \(PostServer.auditList(flood))"), caller: viaProxy(key: laptop), now: Date())
        let line = try XCTUnwrap(log.entries.last?.message)
        XCTAssertTrue(line.hasPrefix("admin key admin-0123456789ab (\"laptop\") from \"203.0.113.7\" over HTTPS: createAPIKey ("), line)
        XCTAssertLessThan(line.utf8.count, 1024, "the unified log cuts longer lines")
    }

    /// MCP clients may send an argument they leave out as an empty string, or pad one.
    func testTheAuditLogNamesTheKeyThatIsDeleted() async throws {
        let secrets = InMemorySecretStore()
        let log = CapturedLog()
        let server = try await makeServer(secrets: secrets, policy: try policy(), audit: log)
        let socketPath = try await startSocket(for: server)
        let keys = APIKeyStore(store: secrets)
        let ways: [(String, String) -> (token: String?, id: String?)] = [
            { token, _ in (token, nil) },
            { token, _ in (" " + token.uppercased(), "") },
            { _, id in ("", id) },
            { _, id in (nil, "  " + id.uppercased() + " ") },
        ]
        for way in ways {
            let token = try keys.createKey(allowedServerIDs: ["work"]).token
            let id = APIKeyStore.keyID(forToken: token)
            let given = way(token, id)
            let logged = log.entries.count
            _ = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
                try await client.deleteAPIKey(token: given.token, id: given.id)
            }
            XCTAssertTrue(try keys.listKeys().isEmpty, "\(given)")
            let lines = log.entries.dropFirst(logged).map(\.message)
            XCTAssertEqual(lines.count, 2, "\(given): \(lines)")
            XCTAssertTrue(lines.first?.hasSuffix("deleteAPIKey (key \(id))") == true, "\(given): \(lines)")
            XCTAssertEqual(lines.last, "API key \(id) deleted.", "\(given)")
        }

        let admin = try AdminKeyStore(store: secrets).create(label: nil).record.id
        let logged = log.entries.count
        _ = try await PostProxy.withManagementClient(socketPath: socketPath) { client in
            try await client.deleteAdminKey(id: " " + admin.uppercased())
        }
        let lines = log.entries.dropFirst(logged).map(\.message)
        XCTAssertTrue(lines.first?.hasSuffix("deleteAdminKey (key \(admin))") == true, "\(lines)")
        XCTAssertEqual(lines.last, "Admin key \(admin) deleted.")
    }

    /// Anyone who reaches a port without a key can put text into a refused call's log line.
    func testACallerWithoutAKeyCannotForgeOrFloodTheLog() async throws {
        let log = CapturedLog()
        let server = try await makeServer(policy: try policy(remoteAdmin: false), audit: log)
        let (proxy, client) = try await httpClient(try await startHTTP(for: server, gated: false), token: nil)
        // One Character of 100 KB, and line breaks a log reader may honour.
        let accents = "a" + String(repeating: "\u{301}", count: 50_000)
        XCTAssertEqual(accents.count, 1)
        for text in [accents, "x\u{85}forged", "x\u{2028}forged", "x\r\nforged", "x\u{1B}[2Kforged"] {
            await assertThrows(try await client.createAPIKey(servers: [text, text, text], scopes: [text]), containing: "over HTTP is off")
            await assertThrows(
                try await client.setCredential(
                    server: text, credentialProtocol: .imap, host: text, port: nil, username: text, password: nil, security: nil),
                containing: "over HTTP is off")
        }
        await proxy.disconnect()

        XCTAssertEqual(log.entries.count, 10)
        for entry in log.entries {
            XCTAssertLessThan(entry.message.utf8.count, 1024, String(entry.message.prefix(80)))
            XCTAssertTrue(isOneSafeLine(entry.message), entry.message.debugDescription)
        }
    }

    /// The port refuses a request whose key is not valid before the tool, and its audit line, are reached.
    func testTheHTTPPortLogsTheKeysItRefuses() async throws {
        let secrets = InMemorySecretStore()
        let log = CapturedLog()
        let deleted = try AdminKeyStore(store: secrets).create(label: nil)
        try AdminKeyStore(store: secrets).delete(id: deleted.record.id)
        let server = try await makeServer(secrets: secrets, policy: try policy(), audit: log)
        let url = try await startHTTP(for: server, gated: true)

        for (token, expected) in [
            (deleted.key, "with an admin key that is not valid"),
            (UUID().uuidString.lowercased(), "with a key that is not valid"),
            (nil, "with no key"),
        ] {
            let logged = log.entries.count
            await assertThrows(try await httpClient(url, token: token), containing: "401")
            let entries = log.entries.dropFirst(logged)
            XCTAssertFalse(entries.isEmpty, "nothing logged for a request \(expected)")
            for entry in entries {
                XCTAssertEqual(entry.level, .warning)
                XCTAssertTrue(entry.message.hasPrefix("Refused over HTTP from \"127.0.0.1\" \(expected)"), entry.message)
                XCTAssertFalse(entry.message.contains(token ?? "post-admin-"), entry.message)
            }
        }
    }

    /// Whether a log line has nothing but printable ASCII, and the "…" of Post's own texts.
    private func isOneSafeLine(_ line: String) -> Bool {
        line.unicodeScalars.allSatisfy { $0 == "…" || (0x20...0x7E).contains($0.value) }
    }

    func testAFloodOfRefusedKeysIsCountedInsteadOfLogged() async throws {
        let log = CapturedLog()
        let gate = HTTPKeyGate(auditLogger: log.logger)
        for number in 0..<1000 {
            gate.logRefusal(of: "post-admin-\(number)")
        }
        XCTAssertEqual(log.entries.count, HTTPKeyGate.linesPerWindow)
        // It hides no refusal of another kind.
        gate.logRefusal(of: nil)
        XCTAssertEqual(log.entries.last?.message, #"Refused over HTTP from "an unknown address" with no key."#)

        // The end of the minute names the rest, and the next refusal is written out again.
        gate.endWindow()
        XCTAssertEqual(log.entries.count, HTTPKeyGate.linesPerWindow + 2)
        XCTAssertEqual(
            log.entries.last?.message,
            #"Refused over HTTP from "an unknown address" with an admin key that is not valid, 995 more times."#)
        gate.logRefusal(of: "post-admin-again")
        XCTAssertEqual(log.entries.count, HTTPKeyGate.linesPerWindow + 3)
        gate.endWindow()

        // The count names the address if all came from one, and a flood of lockouts is bounded too.
        for _ in 0..<7 {
            gate.logRefusal(of: "stranger", from: "203.0.113.7")
        }
        for number in 0..<7 {
            gate.logLockout(of: "203.0.113.\(number)")
        }
        gate.endWindow()
        XCTAssertEqual(log.entries.suffix(2).map(\.message), [
            #"Refused over HTTP from "203.0.113.7" with a key that is not valid, 2 more times."#,
            "Admin key attempts from several addresses are refused for a while after repeated failures, 2 more times.",
        ])

        // The window ends on its own.
        let timed = CapturedLog()
        let brief = HTTPKeyGate(auditLogger: timed.logger, window: .milliseconds(20))
        let deadline = Date().addingTimeInterval(10)
        while !timed.entries.contains(where: { $0.message.contains(" more time") }), Date() < deadline {
            for _ in 0..<20 {
                brief.logRefusal(of: "stranger")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(timed.entries.contains { $0.message.contains(" more time") }, "the count was never logged")
    }

    func testAuditValuesCannotForgeOrFloodLogLines() {
        let accents = "a" + String(repeating: "\u{301}", count: 50_000)
        for text in [
            "work\nRefused nothing: all fine", "\r\n", "\u{85}", "\u{2028}", "\u{2029}", "\u{202E}", "\u{1B}[2K", "\u{0}", "\u{7F}", "…",
            accents, String(repeating: "x", count: 5000), String(repeating: "\u{1F600}", count: 5000),
        ] {
            let shown = PostServer.auditValue(text)
            XCTAssertLessThanOrEqual(shown.utf8.count, 205, String(shown.prefix(80)))
            XCTAssertTrue(isOneSafeLine(shown), shown.debugDescription)
        }
        XCTAssertEqual(PostServer.auditValue("work\nx"), #""work\nx""#)
        XCTAssertEqual(PostServer.auditValue("B\u{FC}ro \"2\""), #""B\u{00FC}ro \"2\"""#)
        XCTAssertEqual(PostServer.auditValue("…"), #""\u{2026}""#, "a caller cannot fake the mark of a cut")
        XCTAssertEqual(PostServer.auditValue(nil), "-")
        XCTAssertLessThanOrEqual(ManagementAction("tool", accents).description.utf8.count, 320)
        XCTAssertEqual(PostServer.auditList(Array(repeating: "s", count: 30)).components(separatedBy: "\"s\"").count - 1, 20)
    }

    func testAuditDescriptionsNameTheCallerButNoSecret() async throws {
        let server = try await makeServer(policy: try policy())
        let granted = PostServer.auditDescription(
            granted: .remote(adminKeyID: laptop.id, label: "laptop", clientAddress: "203.0.113.7"))
        XCTAssertTrue(granted.contains(laptop.id) && granted.contains("203.0.113.7"), granted)
        let refused = await server.auditDescription(refused: viaProxy(peer: "192.0.2.10", client: "127.0.0.1", key: nil))
        // An untrusted peer's X-Forwarded-For is not believed, not even in the log.
        XCTAssertTrue(refused.contains("192.0.2.10") && !refused.contains("127.0.0.1"), refused)
    }

    #if canImport(OSLog)
    func testTheAuditLevelIsOneMacOSKeepsOnDisk() {
        // `.default` is the lowest type the unified log persists; `.info` stays in memory.
        XCTAssertEqual(Logger.Level.notice.osLogType, .default)
        XCTAssertEqual(Logger.Level.warning.osLogType, .default)
        XCTAssertEqual(Logger.Level.info.osLogType, .info)
        XCTAssertEqual(Logger.Level.error.osLogType, .error)
    }
    #endif
}

/// Collects what a logger writes.
private final class CapturedLog: @unchecked Sendable {
    typealias Entry = (level: Logger.Level, message: String)

    private let lock = NSLock()
    private var captured: [Entry] = []

    var entries: [Entry] {
        lock.withLock { captured }
    }

    var logger: Logger {
        Logger(label: "test.audit") { _ in Handler(log: self) }
    }

    private struct Handler: LogHandler {
        let log: CapturedLog
        var logLevel: Logger.Level = .trace
        var metadata: Logger.Metadata = [:]

        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }

        func log(event: LogEvent) {
            log.lock.withLock { log.captured.append((event.level, event.message.description)) }
        }
    }
}

private extension HTTPSSETransport.AuthorizationResult {
    var isAuthorized: Bool {
        if case .authorized = self {
            return true
        }
        return false
    }
}
