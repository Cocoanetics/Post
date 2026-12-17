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

/// `post credential import` (#73): the daemon moves the plain-text passwords of the
/// configuration file into the secret store, then removes them from the file.
///
/// Every test keeps its secrets in an `InMemorySecretStore` and its configuration in a
/// temporary folder; none touches the Keychain or `~/.post.json`.
final class CredentialImportTests: XCTestCase {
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
        let folder: String
        let configurationFile: URL
    }

    /// The configuration of most tests: two servers, unknown keys at every level, a
    /// `command` path with slashes, and a password for IMAP and SMTP of `work`.
    private static let configuration = """
        {
          "futureSetting": {"nested": [1, 2, 3], "enabled": true},
          "httpPort": 8025,
          "servers": {
            "work": {
              "command": "/usr/local/bin/on-mail.sh --flag",
              "idle": true,
              "label": "Work account",
              "credentials": {"host": "imap.work.invalid", "port": 993, "username": "me@work", "password": "work-imap-secret", "note": "keep me"},
              "smtp": {"credentials": {"host": "smtp.work.invalid", "port": 587, "username": "me@work", "password": "work-smtp-secret", "security": "starttls"}, "extra": "kept"}
            },
            "home": {
              "credentials": {"host": "imap.home.invalid", "port": 993, "username": "me@home", "password": "home-secret", "security": "tls"}
            },
            "noPassword": {
              "idle": false
            }
          }
        }
        """

    /// A PostServer on a real Unix socket. The configuration file is written with `mode`,
    /// and, with `symlinked`, `post.json` is a link to `real/post.json`.
    private func startDaemon(
        configurationJSON: String = CredentialImportTests.configuration,
        mode: mode_t = 0o640,
        symlinked: Bool = false,
        secrets: InMemorySecretStore = InMemorySecretStore(),
        policy: ManagementAccessPolicy = ManagementAccessPolicy()
    ) async throws -> Daemon {
        let folder = try makeShortTemporaryFolder()
        let configurationFile = URL(fileURLWithPath: folder).appendingPathComponent("post.json")
        var target = configurationFile
        if symlinked {
            try FileManager.default.createDirectory(atPath: folder + "/real", withIntermediateDirectories: false)
            target = URL(fileURLWithPath: folder + "/real/post.json")
            try FileManager.default.createSymbolicLink(atPath: configurationFile.path, withDestinationPath: "real/post.json")
        }
        try Data(configurationJSON.utf8).write(to: target)
        XCTAssertEqual(chmod(target.path, mode), 0)

        let configuration = try PostServer.loadDaemonConfiguration(from: configurationFile, secretStore: secrets)
        let server = PostServer(
            configuration: configuration, secretStore: secrets,
            configurationFile: configurationFile, managementAccess: policy)
        _ = try await server.primeAPIKeyScopes()

        let socketPath = folder + "/postd.sock"
        try DaemonSocket.validateDirectory(forSocketAt: socketPath)
        let transport = UnixSocketTransport(server: server, path: socketPath)
        try await transport.start()
        let daemon = Daemon(
            server: server, secrets: secrets, socketPath: socketPath, transport: transport, folder: folder,
            configurationFile: configurationFile)
        daemons.append(daemon)
        return daemon
    }

    private func socketClient(_ daemon: Daemon, token: String? = nil) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: daemon.socketPath)))
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    private func stdioClient(to server: PostServer, token: String? = nil) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    private func makeShortTemporaryFolder() throws -> String {
        var template = Array("/tmp/postimport.XXXXXX".utf8CString)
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

    private func json(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func mode(of path: String) -> mode_t {
        var info = stat()
        XCTAssertEqual(stat(path, &info), 0)
        return info.st_mode & 0o7777
    }

    private func isSymlink(_ path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    // MARK: - Moving

    func testImportMovesTheLoginsAndRemovesThePasswords() async throws {
        let daemon = try await startDaemon()
        let original = try Data(contentsOf: daemon.configurationFile)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: nil, keepConfig: false)

        XCTAssertEqual(report.servers.map(\.server), ["home", "work"], "only servers with a password, sorted")
        XCTAssertEqual(report.servers.map(\.outcome), ["moved", "moved"])
        XCTAssertEqual(report.servers.first { $0.server == "work" }?.moved, ["imap", "smtp"])
        XCTAssertEqual(report.servers.first { $0.server == "home" }?.moved, ["imap"])
        XCTAssertTrue(report.servers.allSatisfy(\.passwordsRemoved))
        XCTAssertTrue(report.configUpdated)
        XCTAssertNil(report.configError)
        XCTAssertEqual(report.store, "memory")
        let workSummary = try XCTUnwrap(report.servers.first { $0.server == "work" }?.summary)
        XCTAssertTrue(workSummary.hasPrefix("work: IMAP and SMTP moved into memory"), workSummary)
        XCTAssertTrue(workSummary.contains("passwords removed from"), workSummary)

        // In the store, exactly as in the file.
        let store = CredentialStore(store: daemon.secrets)
        let workIMAP = try XCTUnwrap(try store.fullCredentials(forLabel: "work", type: .imap))
        XCTAssertEqual(workIMAP.password, "work-imap-secret")
        XCTAssertEqual(workIMAP.credential.host, "imap.work.invalid")
        XCTAssertEqual(workIMAP.credential.username, "me@work")
        XCTAssertNil(workIMAP.credential.security)
        let workSMTP = try XCTUnwrap(try store.fullCredentials(forLabel: "work", type: .smtp))
        XCTAssertEqual(workSMTP.password, "work-smtp-secret")
        XCTAssertEqual(workSMTP.credential.port, 587)
        XCTAssertEqual(workSMTP.credential.security, .starttls)
        XCTAssertEqual(try store.fullCredentials(forLabel: "home")?.credential.security, .tls)

        // No password left in the file; everything else kept.
        let text = try String(contentsOf: daemon.configurationFile, encoding: .utf8)
        for secret in ["work-imap-secret", "work-smtp-secret", "home-secret", "\"password\""] {
            XCTAssertFalse(text.contains(secret), "the file still contains \(secret)")
        }
        XCTAssertTrue(text.contains("\"/usr/local/bin/on-mail.sh --flag\""), "slashes are not escaped:\n\(text)")
        XCTAssertFalse(text.contains("\\/"))
        let root = try json(daemon.configurationFile)
        XCTAssertEqual(root["httpPort"] as? Int, 8025)
        let future = try XCTUnwrap(root["futureSetting"] as? [String: Any])
        XCTAssertEqual(future["nested"] as? [Int], [1, 2, 3])
        XCTAssertEqual(future["enabled"] as? Bool, true)
        let servers = try XCTUnwrap(root["servers"] as? [String: Any])
        let work = try XCTUnwrap(servers["work"] as? [String: Any])
        XCTAssertEqual(work["label"] as? String, "Work account")
        XCTAssertEqual(work["idle"] as? Bool, true)
        let workCredentials = try XCTUnwrap(work["credentials"] as? [String: Any])
        XCTAssertEqual(workCredentials["note"] as? String, "keep me")
        XCTAssertEqual(workCredentials["host"] as? String, "imap.work.invalid")
        XCTAssertEqual(workCredentials["port"] as? Int, 993)
        let smtp = try XCTUnwrap(work["smtp"] as? [String: Any])
        XCTAssertEqual(smtp["extra"] as? String, "kept")
        XCTAssertEqual((smtp["credentials"] as? [String: Any])?["security"] as? String, "starttls")
        XCTAssertNotNil(servers["noPassword"])

        // File mode kept; the backup holds the old file, with the same mode.
        XCTAssertEqual(mode(of: daemon.configurationFile.path), 0o640)
        let backup = daemon.configurationFile.path + ".bak"
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: backup)), original)
        XCTAssertEqual(mode(of: backup), 0o640)
        XCTAssertEqual(report.backupFile, backup)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: daemon.folder).filter { $0.contains(".tmp-") }
        XCTAssertEqual(leftovers, [], "no temporary file is left behind")

        // The rewritten file still loads, and the daemon now uses the stored logins.
        XCTAssertNoThrow(try PostConfiguration.loadFile(from: daemon.configurationFile))
        let imap = try await daemon.server.connectionManager.resolveCredentials(forServer: "work")
        XCTAssertEqual(imap.password, "work-imap-secret")
        let sending = try await daemon.server.connectionManager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(sending.password, "work-smtp-secret")
        XCTAssertEqual(sending.port, 587)
        XCTAssertEqual(sending.effectiveSecurity(isSMTP: true), .starttls)

        // The report never carries a password.
        let reportJSON = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        for secret in ["work-imap-secret", "work-smtp-secret", "home-secret"] {
            XCTAssertFalse(reportJSON.contains(secret))
        }

        // Nothing is left to import.
        let again = try await client.importCredentials(server: nil, keepConfig: false)
        XCTAssertEqual(again.servers, [])
        XCTAssertFalse(again.configUpdated)
    }

    func testDaemonRestartedOnTheRewrittenFileUsesTheStore() async throws {
        let daemon = try await startDaemon()
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }
        _ = try await client.importCredentials(server: nil, keepConfig: false)

        let restarted = try PostServer.loadDaemonConfiguration(from: daemon.configurationFile, secretStore: daemon.secrets)
        XCTAssertTrue(restarted.serversWithPasswordsInFile.isEmpty)
        XCTAssertNil(restarted.passwordsInFileWarning(file: daemon.configurationFile, store: "memory"))
        let manager = IMAPConnectionManager(configuration: restarted, credentialStore: CredentialStore(store: daemon.secrets))
        let imap = try await manager.resolveCredentials(forServer: "home")
        XCTAssertEqual(imap.password, "home-secret")
        let sending = try await manager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(sending.password, "work-smtp-secret", "an SMTP login without a password in the file falls through to the store")
    }

    func testOnlyTheNamedServer() async throws {
        let daemon = try await startDaemon()
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "home", keepConfig: false)
        XCTAssertEqual(report.servers.map(\.server), ["home"])

        let store = CredentialStore(store: daemon.secrets)
        XCTAssertNotNil(try store.fullCredentials(forLabel: "home"))
        XCTAssertNil(try store.fullCredentials(forLabel: "work"))
        let text = try String(contentsOf: daemon.configurationFile, encoding: .utf8)
        XCTAssertFalse(text.contains("home-secret"))
        XCTAssertTrue(text.contains("work-imap-secret"), "the other server keeps its password")
        XCTAssertTrue(text.contains("work-smtp-secret"))

        let none = try await client.importCredentials(server: "noPassword", keepConfig: false)
        XCTAssertEqual(none.servers.map(\.outcome), ["nothing"])
        XCTAssertFalse(none.configUpdated)

        await assertThrows(
            try await client.importCredentials(server: "wrok", keepConfig: false), containing: "Unknown server ID 'wrok'")
    }

    // MARK: - The file

    func testSymlinkedConfigurationIsWrittenThroughToItsTarget() async throws {
        let daemon = try await startDaemon(mode: 0o600, symlinked: true)
        let original = try Data(contentsOf: daemon.configurationFile)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: nil, keepConfig: false)
        XCTAssertTrue(report.configUpdated)

        let link = daemon.configurationFile.path
        let target = daemon.folder + "/real/post.json"
        XCTAssertTrue(isSymlink(link), "the link is still a link")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), "real/post.json")
        XCTAssertFalse(try String(contentsOf: URL(fileURLWithPath: target), encoding: .utf8).contains("home-secret"))
        XCTAssertEqual(mode(of: target), 0o600)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: link + ".bak")), original, "the backup sits next to the configured path")
        XCTAssertFalse(isSymlink(link + ".bak"))
    }

    func testKeepConfigLeavesTheFileByteIdentical() async throws {
        let daemon = try await startDaemon()
        let original = try Data(contentsOf: daemon.configurationFile)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: nil, keepConfig: true)
        XCTAssertEqual(report.servers.map(\.outcome), ["moved", "moved"])
        XCTAssertFalse(report.configUpdated)
        XCTAssertNil(report.backupFile)
        XCTAssertTrue(report.servers.allSatisfy { !$0.passwordsRemoved })
        XCTAssertTrue(report.servers.allSatisfy { $0.summary.contains("left unchanged (--keep-config)") })

        XCTAssertEqual(try Data(contentsOf: daemon.configurationFile), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: daemon.configurationFile.path + ".bak"))
        let store = CredentialStore(store: daemon.secrets)
        XCTAssertEqual(try store.fullCredentials(forLabel: "work", type: .smtp)?.password, "work-smtp-secret")

        // The plain import afterwards (once, for the shared file) only strips it.
        let second = try await client.importCredentials(server: nil, keepConfig: false)
        XCTAssertEqual(second.servers.map(\.outcome), ["alreadyStored", "alreadyStored"])
        XCTAssertTrue(second.configUpdated)
        XCTAssertFalse(try String(contentsOf: daemon.configurationFile, encoding: .utf8).contains("\"password\""))
    }

    func testFileChangedMeanwhileIsNotOverwritten() throws {
        let folder = try makeShortTemporaryFolder()
        let file = URL(fileURLWithPath: folder + "/post.json")
        try Data(Self.configuration.utf8).write(to: file)
        let stale = Data("{}".utf8)
        let rewritten = try ConfigurationFileRewriter.removingPasswords(from: stale, logins: [:])
        XCTAssertThrowsError(try ConfigurationFileRewriter.replace(file, with: rewritten, expectedContents: stale))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), Self.configuration)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".bak"))
    }

    // MARK: - Logins already in the store

    func testSameLoginInTheStoreIsOnlyRemovedFromTheFile() async throws {
        let secrets = InMemorySecretStore()
        // Same host and username, another password: the store wins for IMAP, so the file's was never used.
        try CredentialStore(store: secrets).store(
            id: "home", host: "IMAP.home.invalid", port: 143, username: "me@home", password: "stored-secret")
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "home", keepConfig: false)
        let home = try XCTUnwrap(report.servers.first)
        XCTAssertEqual(home.outcome, "alreadyStored")
        XCTAssertEqual(home.alreadyStored, ["imap"])
        XCTAssertEqual(home.moved, [])
        XCTAssertTrue(home.passwordsRemoved)
        XCTAssertTrue(home.summary.contains("IMAP already in memory"), home.summary)

        let stored = try XCTUnwrap(try CredentialStore(store: secrets).fullCredentials(forLabel: "home"))
        XCTAssertEqual(stored.password, "stored-secret", "the stored login is not replaced")
        XCTAssertEqual(stored.credential.port, 143)
        XCTAssertFalse(try String(contentsOf: daemon.configurationFile, encoding: .utf8).contains("home-secret"))
    }

    func testStoredOAuthForTheSameAccountCountsAsStored() async throws {
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).storeOAuth(
            id: "home", host: "imap.home.invalid", port: 993,
            credentials: OAuthCredentials(
                email: "me@home", clientID: "c", clientSecret: nil, accessToken: "a", refreshToken: "r", expiresAt: nil,
                tokenEndpoint: URL(string: "https://oauth.invalid/token")!, smtpHost: nil, smtpPort: nil))
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "home", keepConfig: false)
        XCTAssertEqual(report.servers.first?.outcome, "alreadyStored")
        XCTAssertNotNil(try CredentialStore(store: secrets).oauthCredentials(forLabel: "home"), "the OAuth login stays")
    }

    // MARK: - Conflicts

    func testDifferentUsernameInTheStoreLeavesThatServerUntouched() async throws {
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).store(
            id: "work", host: "imap.work.invalid", port: 993, username: "someone-else@work", password: "theirs")
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: nil, keepConfig: false)
        let work = try XCTUnwrap(report.servers.first { $0.server == "work" })
        XCTAssertEqual(work.outcome, "conflict")
        XCTAssertFalse(work.passwordsRemoved)
        XCTAssertEqual(work.moved, [], "not even the SMTP login, which had no conflict, is moved")
        XCTAssertEqual(work.conflicts.count, 1)
        XCTAssertTrue(work.conflicts[0].contains("someone-else@work"), work.conflicts[0])
        XCTAssertTrue(work.conflicts[0].contains("me@work"), work.conflicts[0])
        XCTAssertTrue(work.summary.hasPrefix("work: left unchanged."), work.summary)
        XCTAssertEqual(report.servers.first { $0.server == "home" }?.outcome, "moved", "other servers go ahead")

        let store = CredentialStore(store: secrets)
        XCTAssertEqual(try store.fullCredentials(forLabel: "work")?.password, "theirs")
        XCTAssertEqual(try store.fullCredentials(forLabel: "work")?.credential.username, "someone-else@work")
        XCTAssertNil(try store.fullCredentials(forLabel: "work", type: .smtp))
        let text = try String(contentsOf: daemon.configurationFile, encoding: .utf8)
        XCTAssertTrue(text.contains("work-imap-secret"))
        XCTAssertTrue(text.contains("work-smtp-secret"))
        XCTAssertFalse(text.contains("home-secret"))
    }

    func testDifferentHostInTheStoreIsAConflict() async throws {
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).store(
            id: "home", host: "imap.elsewhere.invalid", port: 993, username: "me@home", password: "x")
        let daemon = try await startDaemon(secrets: secrets)
        let original = try Data(contentsOf: daemon.configurationFile)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "home", keepConfig: false)
        XCTAssertEqual(report.servers.first?.outcome, "conflict")
        XCTAssertTrue(report.servers.first?.conflicts.first?.contains("imap.elsewhere.invalid") == true)
        XCTAssertFalse(report.configUpdated)
        XCTAssertEqual(try Data(contentsOf: daemon.configurationFile), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: daemon.configurationFile.path + ".bak"))
    }

    func testDifferentStoredSMTPPasswordIsAConflict() async throws {
        // For SMTP the file's login is the one in use, so dropping it would change what is sent with.
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).store(
            id: "work", host: "smtp.work.invalid", port: 587, username: "me@work", password: "stale-smtp",
            type: .smtp, security: .starttls)
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "work", keepConfig: false)
        let work = try XCTUnwrap(report.servers.first)
        XCTAssertEqual(work.outcome, "conflict")
        XCTAssertTrue(work.conflicts.first?.contains("post credential set --server work --protocol smtp") == true)
        XCTAssertNil(try CredentialStore(store: secrets).fullCredentials(forLabel: "work", type: .imap))
        XCTAssertTrue(try String(contentsOf: daemon.configurationFile, encoding: .utf8).contains("work-smtp-secret"))
    }

    func testStoredSMTPLoginOnAnotherPortOrModeIsAConflict() async throws {
        // The file's SMTP login (587, starttls) is the one in use; dropping its password must not
        // switch sending to another port or connection mode, even with the same password.
        let variants: [(port: Int, security: ConnectionSecurity?, label: String)] = [
            (465, .tls, "another port"),
            (465, nil, "another port, mode from the port"),
            (587, .tls, "another mode on the same port"),
        ]
        for variant in variants {
            let secrets = InMemorySecretStore()
            try CredentialStore(store: secrets).store(
                id: "work", host: "smtp.work.invalid", port: variant.port, username: "me@work",
                password: "work-smtp-secret", type: .smtp, security: variant.security)
            let daemon = try await startDaemon(secrets: secrets)
            let original = try Data(contentsOf: daemon.configurationFile)
            let (proxy, client) = try await socketClient(daemon)

            let report = try await client.importCredentials(server: "work", keepConfig: false)
            await proxy.disconnect()
            let work = try XCTUnwrap(report.servers.first)
            XCTAssertEqual(work.outcome, "conflict", variant.label)
            XCTAssertTrue(work.conflicts.first?.contains("port 587 (starttls)") == true, "\(variant.label): \(work.conflicts)")
            XCTAssertEqual(try Data(contentsOf: daemon.configurationFile), original, variant.label)
            XCTAssertNil(try CredentialStore(store: secrets).fullCredentials(forLabel: "work", type: .imap), variant.label)
        }
    }

    func testStoredSMTPLoginWithTheSameEffectiveModeCountsAsStored() async throws {
        // Stored without a mode on 587 means STARTTLS, which is what the file says explicitly.
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).store(
            id: "work", host: "smtp.work.invalid", port: 587, username: "me@work",
            password: "work-smtp-secret", type: .smtp, security: nil)
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "work", keepConfig: false)
        let work = try XCTUnwrap(report.servers.first)
        XCTAssertEqual(work.outcome, "moved")
        XCTAssertEqual(work.moved, ["imap"])
        XCTAssertEqual(work.alreadyStored, ["smtp"])
        let sending = try await daemon.server.connectionManager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(sending.port, 587)
        XCTAssertEqual(sending.effectiveSecurity(isSMTP: true), .starttls)
    }

    func testStoredOAuthOnAnotherSMTPPortCountsAsStored() async throws {
        // The OAuth authorization of the same account sends on its own port (465, TLS), not the
        // file's 587 with STARTTLS. The port check is for password logins only, so the import strips.
        let secrets = InMemorySecretStore()
        try CredentialStore(store: secrets).storeOAuth(
            id: "work", host: "imap.work.invalid", port: 993,
            credentials: OAuthCredentials(
                email: "me@work", clientID: "c", clientSecret: nil, accessToken: "a", refreshToken: "r", expiresAt: nil,
                tokenEndpoint: URL(string: "https://oauth.invalid/token")!, smtpHost: "smtp.work.invalid", smtpPort: 465))
        let daemon = try await startDaemon(secrets: secrets)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let report = try await client.importCredentials(server: "work", keepConfig: false)
        let work = try XCTUnwrap(report.servers.first)
        XCTAssertEqual(work.outcome, "alreadyStored", work.summary)
        XCTAssertEqual(work.alreadyStored, ["imap", "smtp"])
        XCTAssertEqual(work.conflicts, [])
        XCTAssertTrue(work.passwordsRemoved)
        XCTAssertFalse(try String(contentsOf: daemon.configurationFile, encoding: .utf8).contains("work-smtp-secret"))

        let sending = try await daemon.server.connectionManager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(sending.authentication, .xoauth2(OAuthCredentialKey(label: "work", service: .imap)))
        XCTAssertEqual(sending.port, 465)
    }

    // MARK: - Who may import

    func testImportIsRefusedToCallersOutsideTheSocket() async throws {
        let secrets = InMemorySecretStore()
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work", "home"], scopes: ["imap", "smtp"])
        let daemon = try await startDaemon(secrets: secrets)
        let original = try Data(contentsOf: daemon.configurationFile)
        let refused = "only available to local callers"

        // In-process: no session at all.
        await assertThrows(try await daemon.server.importCredentials(server: nil, keepConfig: false), containing: refused)

        // A transport without peer credentials (as TCP/Bonjour and HTTP are), even with a valid key.
        let (proxy, client) = try await stdioClient(to: daemon.server, token: scoped.token)
        defer { Task { await proxy.disconnect() } }
        await assertThrows(try await client.importCredentials(server: nil, keepConfig: false), containing: refused)
        await assertThrows(try await client.importCredentials(server: "work", keepConfig: true), containing: refused)

        XCTAssertEqual(try Data(contentsOf: daemon.configurationFile), original)
        XCTAssertTrue(try CredentialStore(store: secrets).list(type: .imap).isEmpty)
        XCTAssertTrue(try CredentialStore(store: secrets).list(type: .smtp).isEmpty)
    }

    func testImportIsRefusedToAnotherUserOverTheSocket() async throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root is always allowed, so the refusal cannot be shown as root")
        let daemon = try await startDaemon(policy: ManagementAccessPolicy(ownerUID: me &+ 4242))
        let original = try Data(contentsOf: daemon.configurationFile)
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        await assertThrows(try await client.importCredentials(server: nil, keepConfig: false), containing: "uid \(me)")
        XCTAssertEqual(try Data(contentsOf: daemon.configurationFile), original)
        XCTAssertTrue(try CredentialStore(store: daemon.secrets).list(type: .imap).isEmpty)
    }

    func testManagementClientImportsEndToEnd() async throws {
        let daemon = try await startDaemon()
        let report = try await PostProxy.withManagementClient(socketPath: daemon.socketPath) { client in
            try await client.importCredentials(server: "home", keepConfig: false)
        }
        XCTAssertEqual(report.servers.map(\.outcome), ["moved"])
    }

    // MARK: - Hints while passwords remain in the file

    func testListingAndServersPointAtTheFileWithoutPasswords() async throws {
        let daemon = try await startDaemon()
        let (proxy, client) = try await socketClient(daemon)
        defer { Task { await proxy.disconnect() } }

        let listed = try await client.listCredentials(credentialProtocol: nil)
        XCTAssertEqual(listed.map { "\($0.server)/\($0.credentialProtocol)" }, ["home/imap", "work/imap", "work/smtp"])
        XCTAssertTrue(listed.allSatisfy { $0.fromConfigFile == true })
        XCTAssertEqual(listed.first?.store, daemon.configurationFile.path)
        let listedJSON = String(decoding: try JSONEncoder().encode(listed), as: UTF8.self)
        for secret in ["work-imap-secret", "work-smtp-secret", "home-secret"] {
            XCTAssertFalse(listedJSON.contains(secret))
        }
        let onlySMTP = try await client.listCredentials(credentialProtocol: .smtp)
        XCTAssertEqual(onlySMTP.map(\.server), ["work"])

        let servers = try await client.listServers()
        XCTAssertEqual(servers.filter { $0.passwordInConfigFile == true }.map(\.id), ["home", "work"])
        XCTAssertNil(servers.first { $0.id == "noPassword" }?.passwordInConfigFile)

        let configuration = try PostConfiguration.loadFile(from: daemon.configurationFile)
        let warning = try XCTUnwrap(configuration?.passwordsInFileWarning(file: daemon.configurationFile, store: "the login keychain"))
        XCTAssertTrue(warning.contains("servers 'home', 'work'"), warning)
        XCTAssertTrue(warning.contains("post credential import"), warning)
        XCTAssertTrue(warning.contains("the login keychain"), warning)

        let hint = try XCTUnwrap(ConfigPasswordHint.message(servers: ["work", "home", "work"]))
        XCTAssertTrue(hint.contains("servers 'home', 'work'"), hint)
        XCTAssertTrue(hint.contains("post credential import"), hint)
        XCTAssertNil(ConfigPasswordHint.message(servers: []))

        // After the import, the hints are gone.
        _ = try await client.importCredentials(server: nil, keepConfig: false)
        let after = try await client.listCredentials(credentialProtocol: nil)
        XCTAssertTrue(after.allSatisfy { $0.fromConfigFile != true })
        XCTAssertEqual(after.count, 3)
        let serversAfter = try await client.listServers()
        XCTAssertTrue(serversAfter.allSatisfy { $0.passwordInConfigFile == nil })
    }

    func testCredentialsWithoutPasswordDecode() throws {
        let data = Data(#"{"host": "h", "port": 993, "username": "u"}"#.utf8)
        let login = try JSONDecoder().decode(PostConfiguration.ServerConfiguration.Credentials.self, from: data)
        XCTAssertEqual(login.password, "")
        XCTAssertFalse(login.hasPassword)
    }
}
