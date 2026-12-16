import Foundation
import SwiftMCP
import XCTest
@testable import PostServer

/// The daemon's API-key check works for both MCP protocol eras.
///
/// A legacy-era client sends its token once in `initialize`, which SwiftMCP stores on the
/// session. A modern-era client (the default of a current SwiftMCP client) has no
/// `initialize` and sends the token in each request's `_meta` instead.
final class APIKeyEraTests: XCTestCase {
    /// Server IDs no real configuration uses, so `listServers` finds no stored login for them.
    private let allowedID = "api-key-era-test-allowed"
    private let otherID = "api-key-era-test-other"

    private func makeServer() throws -> (PostServer, token: String) {
        let secrets = InMemorySecretStore()
        let keys = APIKeyStore(store: secrets)
        let record = try keys.createKey(allowedServerIDs: [allowedID])
        let inline = PostConfiguration.ServerConfiguration.Credentials(
            host: "imap.example.invalid", port: 993, username: "me", password: "unused")
        let configuration = PostConfiguration(
            servers: [
                allowedID: .init(credentials: inline),
                otherID: .init(credentials: inline),
            ],
            httpPort: nil)
        return (PostServer(
            configuration: configuration, secretStore: secrets,
            configurationFile: URL(fileURLWithPath: "/nonexistent/post-test.json")), record.token)
    }

    private func connect(
        to server: PostServer, token: String?, era: MCPClientEraPreference
    ) async throws -> MCPServerProxy {
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.setEraPreference(era)
        if let token {
            await proxy.setMeta(["accessToken": .string(token)])
        }
        try await proxy.connect()
        return proxy
    }

    private func primed() async throws -> (PostServer, String) {
        let (server, token) = try makeServer()
        let count = try await server.primeAPIKeyScopes()
        XCTAssertEqual(count, 1)
        return (server, token)
    }

    func testModernEraTokenIsAccepted() async throws {
        let (server, token) = try await primed()
        let proxy = try await connect(to: server, token: token, era: .auto)
        defer { Task { await proxy.disconnect() } }

        let negotiated = await proxy.negotiatedEra
        XCTAssertEqual(negotiated, .modern, "a default client should speak the modern era")

        let servers = try await PostProxy(proxy: proxy).listServers()
        XCTAssertEqual(servers.map(\.id), [allowedID], "the key's scope limits the listed servers")
    }

    func testModernEraWrongTokenIsRejected() async throws {
        let (server, _) = try await primed()
        let proxy = try await connect(to: server, token: UUID().uuidString.lowercased(), era: .auto)
        defer { Task { await proxy.disconnect() } }

        do {
            _ = try await PostProxy(proxy: proxy).listServers()
            XCTFail("an unknown API key must be rejected")
        } catch {
            XCTAssertTrue(
                String(describing: error).contains("Invalid API key")
                    || error.localizedDescription.contains("Invalid API key"),
                "unexpected error: \(error)")
        }
    }

    func testModernEraMissingTokenIsRejected() async throws {
        let (server, _) = try await primed()
        let proxy = try await connect(to: server, token: nil, era: .auto)
        defer { Task { await proxy.disconnect() } }

        do {
            _ = try await PostProxy(proxy: proxy).listServers()
            XCTFail("a call without an API key must be rejected once keys exist")
        } catch {
            XCTAssertTrue(
                String(describing: error).localizedCaseInsensitiveContains("API key"),
                "unexpected error: \(error)")
        }
    }

    func testLegacyEraTokenIsStillAccepted() async throws {
        let (server, token) = try await primed()
        let proxy = try await connect(to: server, token: token, era: .legacy)
        defer { Task { await proxy.disconnect() } }

        let negotiated = await proxy.negotiatedEra
        XCTAssertEqual(negotiated, .legacy)

        let servers = try await PostProxy(proxy: proxy).listServers()
        XCTAssertEqual(servers.map(\.id), [allowedID])
    }
}
