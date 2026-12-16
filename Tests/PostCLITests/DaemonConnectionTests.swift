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

/// The CLI reaches the daemon over the Unix socket first (#77).
final class DaemonConnectionTests: XCTestCase {
    // MARK: - Socket-first choice

    func testSocketComesBeforeBonjour() {
        XCTAssertEqual(
            DaemonConnection.endpoints(socketPath: "/s/postd.sock", bonjourAvailable: true, instanceName: "Post"),
            [.unixSocket(path: "/s/postd.sock"), .bonjour(instanceName: "Post")])
    }

    func testOnlySocketWithoutNetworkFramework() {
        XCTAssertEqual(
            DaemonConnection.endpoints(socketPath: "/s/postd.sock", bonjourAvailable: false),
            [.unixSocket(path: "/s/postd.sock")])
    }

    func testBonjourAloneWhenSocketPathUnusable() {
        XCTAssertEqual(
            DaemonConnection.endpoints(socketPath: nil, bonjourAvailable: true, instanceName: "Post"),
            [.bonjour(instanceName: "Post")])
    }

    func testPlatformBonjourAvailability() {
        #if canImport(Network)
        XCTAssertTrue(DaemonConnection.bonjourAvailable)
        #else
        XCTAssertFalse(DaemonConnection.bonjourAvailable)
        #endif
    }

    func testFallsBackOnlyWhenNoSocketAnswers() {
        XCTAssertTrue(DaemonConnection.isNoAnswer(UnixSocketError.connectionFailed(path: "/x", errno: ENOENT)))
        XCTAssertTrue(DaemonConnection.isNoAnswer(UnixSocketError.connectionFailed(path: "/x", errno: ECONNREFUSED)))
        XCTAssertTrue(DaemonConnection.isNoAnswer(UnixSocketError.pathTooLong(path: "/x", length: 200, limit: 103)))
        // A daemon that answered and refused stays refused.
        XCTAssertFalse(DaemonConnection.isNoAnswer(PostServerError.invalidAPIKey))
        XCTAssertFalse(DaemonConnection.isNoAnswer(CancellationError()))
    }

    func testMissingSocketWithoutBonjourSaysDaemonIsNotRunning() async throws {
        let path = "/tmp/post-missing-\(getpid())-\(UInt32.random(in: 0 ... .max)).sock"
        do {
            _ = try await DaemonConnection.connect(socketPath: path, bonjourAvailable: false)
            XCTFail("connecting to a missing socket must fail")
        } catch let error as DaemonConnectionError {
            guard case .notRunning(let reportedPath, _) = error else {
                return XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(reportedPath, path)
            XCTAssertTrue(error.localizedDescription.contains("post daemon start"), error.localizedDescription)
        }
    }

    // MARK: - End to end over the socket

    /// Serves PostServer on a socket in a short temporary folder, calls a tool through the
    /// CLI's own client path, and checks the daemon saw the caller's real user ID.
    func testToolCallOverSocketCarriesPeerCredentials() async throws {
        let folder = try makeShortTemporaryFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socketPath = folder + "/postd.sock"

        let serverID = "daemon-connection-test"
        let inline = PostConfiguration.ServerConfiguration.Credentials(
            host: "imap.example.invalid", port: 993, username: "me", password: "unused")
        let server = PostServer(
            configuration: PostConfiguration(servers: [serverID: .init(credentials: inline)], httpPort: nil),
            secretStore: InMemorySecretStore(),
            configurationFile: URL(fileURLWithPath: "/nonexistent/post-test.json"))
        _ = try await server.primeAPIKeyScopes()

        let transport = UnixSocketTransport(server: server, path: socketPath)
        try await transport.start()
        do {
            var info = stat()
            XCTAssertEqual(lstat(socketPath, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFSOCK)
            XCTAssertEqual(info.st_mode & 0o777, 0o600, "only the owner may connect")

            // bonjourAvailable: false proves the call went over the socket, not TCP.
            let ids = try await PostProxy.withClient(socketPath: socketPath, bonjourAvailable: false) { client in
                try await client.listServers().map(\.id)
            }
            XCTAssertEqual(ids, [serverID])

            let caller = await server.lastSocketCaller
            XCTAssertEqual(caller?.uid, UInt32(geteuid()))
            XCTAssertEqual(caller?.gid, UInt32(getegid()))
        } catch {
            try? await transport.stop()
            throw error
        }
        try await transport.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "stopping removes the socket")
    }

    /// A folder under /tmp: the per-user temporary folder on macOS is long enough to eat
    /// half of the 103-byte socket path budget.
    private func makeShortTemporaryFolder() throws -> String {
        var template = Array("/tmp/postsock.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return String(cString: created)
    }
}
