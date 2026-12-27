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

/// Who may attach a file to a draft by its path on the daemon's machine: only the daemon's own
/// user (and root), over the Unix socket. An API key limits its holder to servers, not to files.
///
/// No test has a mail server: a draft that gets past the file step fails to connect to one.
final class DraftAttachmentAccessTests: XCTestCase {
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

    /// Port 1 on this machine: nothing listens there, so connecting fails at once.
    private static let configurationJSON = """
        {"servers": {"work": {"credentials": {"host": "127.0.0.1", "port": 1, "username": "me@work", "password": "secret"}}}}
        """

    private func makeServer(
        secrets: InMemorySecretStore = InMemorySecretStore(),
        policy: ManagementAccessPolicy = ManagementAccessPolicy()
    ) async throws -> PostServer {
        let configurationFile = URL(fileURLWithPath: try makeShortTemporaryFolder()).appendingPathComponent("post.json")
        try Data(Self.configurationJSON.utf8).write(to: configurationFile)
        let server = PostServer(
            configuration: try PostServer.loadDaemonConfiguration(from: configurationFile, secretStore: secrets),
            secretStore: secrets, configurationFile: configurationFile, managementAccess: policy)
        _ = try await server.primeAPIKeyScopes()
        servers.append(server)
        return server
    }

    /// The server on a real Unix socket.
    private func startSocket(for server: PostServer) async throws -> String {
        let socketPath = try makeShortTemporaryFolder() + "/postd.sock"
        let transport = UnixSocketTransport(server: server, path: socketPath)
        try await transport.start()
        transports.append(transport)
        return socketPath
    }

    private func connect(_ config: MCPServerConfig, token: String?) async throws -> (MCPServerProxy, PostProxy) {
        let proxy = MCPServerProxy(config: config)
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return (proxy, PostProxy(proxy: proxy))
    }

    private func makeShortTemporaryFolder() throws -> String {
        var template = Array("/tmp/postdraft.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let path = String(cString: created)
        cleanup.append(path)
        return path
    }

    /// A folder with one file in it, `report.txt`.
    private func makeFolderWithAFile() throws -> String {
        let folder = try makeShortTemporaryFolder()
        try Data("for the daemon's user only".utf8).write(to: URL(fileURLWithPath: folder + "/report.txt"))
        return folder
    }

    /// What drafting with `attachments` ends in: the error, since nothing answers as a mail server.
    private func answer(from client: PostProxy, attachments: String?) async -> String {
        do {
            let draft = try await client.createDraft(
                serverId: "work", from: "me@work.invalid", to: "you@work.invalid", subject: "s", body: "b",
                format: .text, cc: nil, bcc: nil, attachments: attachments, mailbox: nil, inReplyTo: nil,
                references: nil)
            return "created \(draft)"
        } catch {
            return error.localizedDescription
        }
    }

    private func assertReachesTheMailServer(
        _ answer: String, _ message: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(answer.localizedCaseInsensitiveContains("connect"), "\(message): \(answer)", file: file, line: line)
        XCTAssertFalse(answer.contains("--attach"), "\(message): \(answer)", file: file, line: line)
    }

    /// `client` gets one and the same refusal for every path, so it cannot even learn which files
    /// exist, and can still make a draft without files.
    private func assertCannotNameFiles(
        _ client: PostProxy, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let folder = try makeFolderWithAFile()
        var answers: Set<String> = []
        for path in ["report.txt", "missing.txt", "*.txt", "*.none", "report.txt,\(folder)/missing.txt"] {
            answers.insert(await answer(from: client, attachments: "\(folder)/\(path)"))
        }
        XCTAssertEqual(answers.count, 1, "the answers tell files apart: \(answers)", file: file, line: line)
        let refusal = answers.first ?? ""
        XCTAssertTrue(
            refusal.contains("Unix socket"), "names no way out: \(refusal)",
            file: file, line: line)
        XCTAssertFalse(refusal.contains(folder), refusal, file: file, line: line)

        assertReachesTheMailServer(
            await answer(from: client, attachments: nil), "a draft without files", file: file, line: line)
        assertReachesTheMailServer(
            await answer(from: client, attachments: ""), "an empty list, as some clients send", file: file, line: line)
    }

    // MARK: - Over the network

    func testCallersOverHTTPCannotNameFiles() async throws {
        let secrets = InMemorySecretStore()
        let server = try await makeServer(secrets: secrets)
        let transport = PostDaemon.Start.httpTransport(server: server, host: "127.0.0.1", port: 0, remoteAdmin: false)
        try await transport.start()
        transports.append(transport)
        let config = MCPServerConfig.sse(config: MCPServerSseConfig(url: URL(string: "http://127.0.0.1:\(transport.port)/mcp")!))

        // While no API key exists, and with a key limited to this one server.
        let (open, openClient) = try await connect(config, token: nil)
        try await assertCannotNameFiles(openClient)
        await open.disconnect()

        let key = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"])
        _ = try await server.primeAPIKeyScopes()
        let (scoped, scopedClient) = try await connect(config, token: key.token)
        try await assertCannotNameFiles(scopedClient)
        await scoped.disconnect()
    }

    #if canImport(Network)
    func testCallersOverTCPCannotNameFiles() async throws {
        let secrets = InMemorySecretStore()
        let server = try await makeServer(secrets: secrets)
        // A name of its own, so that nothing takes it for the user's daemon.
        let transport = TCPBonjourTransport(server: server, instanceName: "PostTests-\(UUID().uuidString)")
        try await transport.start()
        transports.append(transport)
        var bound = transport.port
        for _ in 0..<500 where bound == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
            bound = transport.port
        }
        let config = MCPServerConfig.tcp(config: MCPServerTcpConfig(host: "127.0.0.1", port: try XCTUnwrap(bound)))

        let (open, openClient) = try await connect(config, token: nil)
        try await assertCannotNameFiles(openClient)
        await open.disconnect()

        let key = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["work"])
        _ = try await server.primeAPIKeyScopes()
        let (scoped, scopedClient) = try await connect(config, token: key.token)
        try await assertCannotNameFiles(scopedClient)
        await scoped.disconnect()
    }
    #endif

    func testACallWithoutASessionCannotNameFiles() async throws {
        // SwiftMCP's OpenAPI endpoints call tools without a session, so having none is no proof
        // of a caller inside the daemon.
        let server = try await makeServer()
        let folder = try makeFolderWithAFile()
        do {
            _ = try await server.createDraft(
                serverId: "work", from: "me@work.invalid", to: "you@work.invalid", subject: "s", body: "b",
                attachments: folder + "/report.txt")
            XCTFail("there is no mail server")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Unix socket"), error.localizedDescription)
        }
    }

    // MARK: - Over the socket

    func testTheDaemonsUserCanNameFilesOverTheSocket() async throws {
        let server = try await makeServer()
        let socketPath = try await startSocket(for: server)
        let folder = try makeFolderWithAFile()

        // The way in of `post draft --attach`.
        try await PostProxy.withClient(socketPath: socketPath, bonjourAvailable: false) { client in
            let attached = await answer(from: client, attachments: folder + "/report.txt")
            assertReachesTheMailServer(attached, "an existing file")
            let matched = await answer(from: client, attachments: folder + "/*.txt")
            assertReachesTheMailServer(matched, "a pattern that matches")

            let missing = await answer(from: client, attachments: folder + "/missing.txt")
            XCTAssertTrue(missing.contains("File not found"), missing)
            let unmatched = await answer(from: client, attachments: folder + "/*.none")
            XCTAssertTrue(unmatched.contains("No files matched"), unmatched)
        }
    }

    func testAnAdminGroupMemberCannotNameFilesOverTheSocket() async throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "root is always allowed")
        // The daemon pretends to run as another user, whose files this user may not read.
        let server = try await makeServer(
            policy: ManagementAccessPolicy(ownerUID: me &+ 4242, adminGroupID: UInt32(getegid())))
        let socketPath = try await startSocket(for: server)

        let (member, client) = try await connect(.unix(config: MCPServerUnixConfig(path: socketPath)), token: nil)
        try await assertCannotNameFiles(client)
        await member.disconnect()
    }
}
