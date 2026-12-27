#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
import SwiftMCP
import SwiftMail
import Synchronization
@testable import post
@testable import PostServer

final class AttachmentPathAccessTests: XCTestCase {
    private final class Capture: Sendable {
        let operations = Mutex<[String]>([])
        let drafts = Mutex<[Email]>([])
    }

    private func fixture(policy: ManagementAccessPolicy = ManagementAccessPolicy()) async -> (PostServer, Capture, InMemorySecretStore) {
        let secrets = InMemorySecretStore()
        let server = PostServer(configuration: PostConfiguration(servers: [:], httpPort: nil), secretStore: secrets, managementAccess: policy)
        let capture = Capture()
        await server.configureDraftTesting(fileAccess: { operation in
            capture.operations.withLock { $0.append(operation) }
        }, writer: { email, mailbox in
            capture.drafts.withLock { $0.append(email) }
            return DraftResult(mailbox: mailbox ?? "Drafts", uid: 1)
        })
        addTeardownBlock { await server.shutdown() }
        return (server, capture, secrets)
    }

    private func folder() throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/postattach-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func paths() throws -> [String] {
        let directory = try folder()
        let existing = directory.appendingPathComponent("image.png")
        try Data("isolated attachment".utf8).write(to: existing)
        let unreadable = directory.appendingPathComponent("unreadable.txt")
        try Data("unreadable".utf8).write(to: unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        return [existing.path, directory.appendingPathComponent("missing").path,
                unreadable.path, directory.path + "/*.png", "~/post-attachment-missing-*.png", " ", ","]
    }

    private func draft(_ client: PostProxy, attachments: String?, serverId: String = "fixture") async throws -> DraftResult {
        try await client.createDraft(serverId: serverId, from: "a@example.com", to: "b@example.com",
                                     subject: "isolated", body: "![inline](attachment:image.png)", format: .markdown,
                                     attachments: attachments)
    }

    private func refused(_ client: PostProxy, paths: [String], capture: Capture) async {
        for path in paths {
            do {
                _ = try await draft(client, attachments: path)
                XCTFail("expected socket-only refusal")
            } catch {
                XCTAssertTrue(String(describing: error).contains("Unix socket"), "unexpected error: \(error)")
            }
        }
        XCTAssertEqual(capture.operations.withLock { $0 }, [])
        XCTAssertTrue(capture.drafts.withLock { $0.isEmpty })
    }

    private func connect(_ config: MCPServerConfig, token: String? = nil) async throws -> PostProxy {
        let proxy = MCPServerProxy(config: config)
        if let token { await proxy.setMeta(["accessToken": .string(token)]) }
        try await proxy.connect()
        addTeardownBlock { await proxy.disconnect() }
        return PostProxy(proxy: proxy)
    }

    func testOwnerRootAndEffectiveGroupPolicy() throws {
        let policy = ManagementAccessPolicy(ownerUID: 1001, adminGroupID: 2001, remoteAdmin: true)
        for peer in [PeerCredentials(uid: 1001, gid: 99, pid: nil),
                     PeerCredentials(uid: 0, gid: 99, pid: nil)] {
            XCTAssertNoThrow(try PostServer.authorizeAttachmentPaths(peer: peer, policy: policy))
        }
        XCTAssertThrowsError(try PostServer.authorizeAttachmentPaths(peer: .init(uid: 99, gid: 2001, pid: nil), policy: policy))
        XCTAssertThrowsError(try PostServer.authorizeAttachmentPaths(peer: nil, policy: policy))
        XCTAssertThrowsError(try PostServer.authorizeAttachmentPaths(peer: .init(uid: 99, gid: 99, pid: nil), policy: policy))
    }

    func testRealUnixSocketDraftsRegularInlineAndEmptyAttachments() async throws {
        let (server, capture, _) = await fixture()
        let transport = UnixSocketTransport(server: server, path: try folder().appendingPathComponent("post.sock").path)
        try await transport.start()
        addTeardownBlock { try? await transport.stop() }
        let client = try await connect(.unix(config: MCPServerUnixConfig(path: transport.path)))
        let path = try paths()[0]
        _ = try await draft(client, attachments: path)
        _ = try await client.createDraft(serverId: "fixture", from: "a@example.com", to: "b@example.com",
                                         subject: "regular", body: "plain", attachments: path)
        for empty in [nil, ""] as [String?] { _ = try await draft(client, attachments: empty) }
        let drafts = capture.drafts.withLock { $0 }
        XCTAssertEqual(drafts.count, 4)
        XCTAssertEqual(drafts[0].attachments?.first?.isInline, true)
        XCTAssertEqual(drafts[1].attachments?.first?.isInline, false)
        XCTAssertNil(drafts[2].attachments)
        XCTAssertNil(drafts[3].attachments)
        XCTAssertEqual(capture.operations.withLock { $0 }, ["expand", "probe", "read", "expand", "probe", "read"])
    }

    func testRealSocketEffectiveGroupAdmissionAndUnauthorizedPeerRefusal() async throws {
        for admitted in [true, false] {
            let policy = ManagementAccessPolicy(ownerUID: UInt32.max,
                adminGroupID: admitted ? UInt32(getegid()) : nil)
            let (server, capture, _) = await fixture(policy: policy)
            let socket = UnixSocketTransport(server: server, path: try folder().appendingPathComponent("post.sock").path)
            try await socket.start()
            addTeardownBlock { try? await socket.stop() }
            let client = try await connect(.unix(config: MCPServerUnixConfig(path: socket.path)))
            if geteuid() == 0 {
                _ = try await draft(client, attachments: try paths()[0])
                XCTAssertEqual(capture.drafts.withLock { $0.count }, 1)
            } else {
                await refused(client, paths: try paths(), capture: capture)
            }
        }
    }

    func testHTTPAndStdioRefuseEveryPathWithAPIAndAdminKeys() async throws {
        let policy = ManagementAccessPolicy(remoteAdmin: true, trustedProxies: try ManagementAccessPolicy.resolveTrustedProxies(["127.0.0.1"]))
        let (server, capture, secrets) = await fixture(policy: policy)
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"], scopes: ["imap"])
        let unscoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"])
        let admin = try AdminKeyStore(store: secrets).create(label: "isolated")
        _ = try await server.primeAPIKeyScopes()
        let transport = PostDaemon.Start.httpTransport(server: server, host: "127.0.0.1", port: 0, remoteAdmin: true)
        try await transport.start()
        addTeardownBlock { try? await transport.stop() }
        let url = URL(string: "http://127.0.0.1:\(transport.port)/mcp")!
        let paths = try paths()
        for token in [scoped.token, unscoped.token, admin.key] {
            let http = try await connect(.sse(config: MCPServerSseConfig(url: url, headers: ["Authorization": "Bearer " + token])))
            await refused(http, paths: paths, capture: capture)
            let stdio = try await connect(.stdioHandles(server: server), token: token)
            await refused(stdio, paths: paths, capture: capture)
        }
    }

    #if canImport(Network)
    func testRealTCPRefusesPathsAndDoesNotReuseSocketIdentity() async throws {
        let (server, capture, secrets) = await fixture()
        let socket = UnixSocketTransport(server: server, path: try folder().appendingPathComponent("post.sock").path)
        try await socket.start()
        addTeardownBlock { try? await socket.stop() }
        let local = try await connect(.unix(config: MCPServerUnixConfig(path: socket.path)))
        _ = try await local.listServers()
        let tcp = TCPBonjourTransport(server: server, instanceName: "attachment-test-" + UUID().uuidString)
        try await tcp.start()
        addTeardownBlock { try? await tcp.stop() }
        for _ in 0..<200 where tcp.port == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try XCTUnwrap(tcp.port)
        let client = try await connect(.tcp(config: MCPServerTcpConfig(host: "127.0.0.1", port: port)))
        await refused(client, paths: try paths(), capture: capture)
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"], scopes: ["imap"])
        let unscoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"])
        let admin = try AdminKeyStore(store: secrets).create(label: "tcp-test")
        _ = try await server.primeAPIKeyScopes()
        for token in [scoped.token, unscoped.token, admin.key] {
            let keyed = try await connect(.tcp(config: MCPServerTcpConfig(host: "127.0.0.1", port: port)), token: token)
            await refused(keyed, paths: try paths(), capture: capture)
        }
        let mailClient = try await connect(.tcp(config: MCPServerTcpConfig(host: "127.0.0.1", port: port)), token: scoped.token)
        for empty in [nil, ""] as [String?] { _ = try await draft(mailClient, attachments: empty) }
        XCTAssertEqual(capture.drafts.withLock { $0.count }, 2)
    }
    #endif

    func testSocketStillEnforcesMailScopeAndServerRestrictions() async throws {
        let (server, capture, secrets) = await fixture()
        let smtp = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"], scopes: ["smtp"])
        let other = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["other"], scopes: ["imap"])
        _ = try await server.primeAPIKeyScopes()
        let socket = UnixSocketTransport(server: server, path: try folder().appendingPathComponent("post.sock").path)
        try await socket.start()
        addTeardownBlock { try? await socket.stop() }
        for (token, fragment) in [(smtp.token, "imap"), (other.token, "not authorized")] {
            let client = try await connect(.unix(config: MCPServerUnixConfig(path: socket.path)), token: token)
            do {
                _ = try await draft(client, attachments: try paths()[0])
                XCTFail("expected mail authorization error")
            } catch {
                XCTAssertTrue(String(describing: error).contains(fragment), "unexpected error: \(error)")
            }
        }
        XCTAssertEqual(capture.operations.withLock { $0 }, [])
        XCTAssertTrue(capture.drafts.withLock { $0.isEmpty })
    }

    #if os(macOS)
    /// A real TLS endpoint with a private test CA; curl verifies its certificate and
    /// hostname, and the proxy supplies the forwarding headers on the backend hop.
    func testVerifiedTLSProxyCannotGrantAttachmentAccess() async throws {
        let policy = ManagementAccessPolicy(remoteAdmin: true, trustedProxies: try ManagementAccessPolicy.resolveTrustedProxies(["127.0.0.1"]))
        let (server, capture, secrets) = await fixture(policy: policy)
        let admin = try AdminKeyStore(store: secrets).create(label: "tls-test")
        let scoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"], scopes: ["imap"])
        let unscoped = try APIKeyStore(store: secrets).createKey(allowedServerIDs: ["fixture"])
        _ = try await server.primeAPIKeyScopes()
        let http = PostDaemon.Start.httpTransport(server: server, host: "127.0.0.1", port: 0, remoteAdmin: true)
        try await http.start()
        addTeardownBlock { try? await http.stop() }
        let directory = try folder()
        let cert = directory.appendingPathComponent("cert.pem").path
        let key = directory.appendingPathComponent("key.pem").path
        let config = directory.appendingPathComponent("openssl.cnf")
        try """
        [req]
        distinguished_name=dn
        x509_extensions=ext
        prompt=no
        [dn]
        CN=localhost
        [ext]
        subjectAltName=DNS:localhost
        basicConstraints=critical,CA:TRUE
        """.write(to: config, atomically: true, encoding: .utf8)
        _ = try command("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                                              "-keyout", key, "-out", cert, "-config", config.path])
        let ready = directory.appendingPathComponent("port")
        let script = directory.appendingPathComponent("proxy.py")
        try """
        import http.server, http.client, ssl, sys
        class Proxy(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                conn = http.client.HTTPConnection('127.0.0.1', int(sys.argv[1]), timeout=10)
                headers = dict(self.headers)
                headers['X-Forwarded-Proto'] = 'https'
                headers['X-Forwarded-For'] = '127.0.0.1'
                conn.request('POST', '/mcp', body, headers)
                response = conn.getresponse()
                data = response.read()
                self.send_response(response.status)
                self.send_header('Content-Type', response.getheader('Content-Type', 'application/json'))
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                conn.close()
            def log_message(self, *args): pass
        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Proxy)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(sys.argv[2], sys.argv[3])
        server.socket = context.wrap_socket(server.socket, server_side=True)
        with open(sys.argv[4], 'w') as f: f.write(str(server.server_port))
        server.serve_forever()
        """.write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, String(http.port), cert, key, ready.path]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let port = try String(contentsOf: ready, encoding: .utf8)
        for token in [admin.key, scoped.token, unscoped.token] {
            for path in try paths() {
                let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [
                    "_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"],
                    "name": "createDraft", "arguments": ["serverId": "fixture", "from": "a@example.com",
                    "to": "b@example.com", "subject": "tls", "body": "![inline](attachment:image.png)",
                    "format": "markdown", "attachments": path]]]
                let input = directory.appendingPathComponent("request.json")
                try JSONSerialization.data(withJSONObject: request).write(to: input)
                let response = try command("/usr/bin/curl", ["--silent", "--show-error", "--max-time", "15",
                    "--noproxy", "*", "--cacert", cert, "-H", "Authorization: Bearer " + token,
                    "-H", "Content-Type: application/json", "-H", "Accept: application/json, text/event-stream",
                    "-H", "Mcp-Method: tools/call", "-H", "Mcp-Name: createDraft",
                    "-H", "MCP-Protocol-Version: 2026-07-28", "--data-binary", "@" + input.path,
                    "https://localhost:" + port + "/mcp"])
                XCTAssertTrue(response.contains("Unix socket"), response)
            }
        }
        XCTAssertEqual(capture.operations.withLock { $0 }, [])
        XCTAssertTrue(capture.drafts.withLock { $0.isEmpty })
    }

    private func command(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "AttachmentTLSFixture", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text
    }
    #endif

    func testMissingSessionRefusesBeforeLookingForFile() async throws {
        let (server, capture, _) = await fixture()
        for path in try paths() {
            do {
                _ = try await server.createDraft(
                    serverId: "fixture", from: "a@example.com", to: "b@example.com",
                    subject: "test", body: "![inline](attachment:image.png)", format: .markdown,
                    attachments: path)
                XCTFail("expected socket-only attachment refusal")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("Unix socket"), "unexpected error: \(error)")
            }
        }
        XCTAssertEqual(capture.operations.withLock { $0 }, [])
        XCTAssertTrue(capture.drafts.withLock { $0.isEmpty })
        for empty in [nil, ""] as [String?] {
            _ = try await server.createDraft(serverId: "fixture", from: "a@example.com", to: "b@example.com",
                                             subject: "test", body: "ordinary", attachments: empty)
        }
        XCTAssertEqual(capture.drafts.withLock { $0.count }, 2)
    }
}
