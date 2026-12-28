#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import PostServer
import SwiftMCP

extension PostProxy {
    /// Connects to the daemon for managing API keys and credentials, which only the daemon
    /// may read or write (#71), and runs `operation` with the client.
    ///
    /// Only over the daemon's Unix socket, never Bonjour/TCP: the daemon refuses these tools
    /// anywhere else, and passwords must not travel over the network. Before connecting, the
    /// entire pathname excludes untrusted writers and the endpoint belongs to the pinned
    /// service owner, or to the current user/root when there is no pin. No API key is sent: the daemon authorizes management on the
    /// caller's user, which the kernel reports.
    static func withManagementClient<T>(
        socketPath: String? = nil,
        configurationFile: URL = PostConfiguration.defaultFileURL,
        beforeConnect: (String) throws -> Void = { _ in },
        _ operation: (PostProxy) async throws -> T
    ) async throws -> T {
        let settings = try PostConfiguration.clientSocketSettings(in: configurationFile)
        let requestedPath = try DaemonSocket.path(configuredPath: socketPath ?? settings.socketPath)
        let context = try DaemonSocket.validatedEndpoint(at: requestedPath, socketOwner: settings.socketOwner)
        let path = context.directory + (context.directory == "/" ? "" : "/") + URL(fileURLWithPath: requestedPath).lastPathComponent
        defer { withExtendedLifetime(context) {} }
        try beforeConnect(path)
        // Revalidate at the actual connector boundary. The guarantee still comes from
        // excluding untrusted writers, not from these repeated checks or a peer probe.
        let connectingContext = try DaemonSocket.validatedEndpoint(at: path, socketOwner: settings.socketOwner)
        defer { withExtendedLifetime(connectingContext) {} }

        let proxy = MCPServerProxy(config: DaemonEndpoint.unixSocket(path: path).serverConfig)
        do {
            try await proxy.connect()
        } catch {
            await proxy.disconnect()
            if DaemonConnection.isNoAnswer(error) {
                var reason = error.localizedDescription
                if case .connectionFailed(_, let code)? = error as? UnixSocketError {
                    reason = String(cString: strerror(code))
                }
                throw DaemonConnectionError.notRunning(socketPath: path, reason: reason)
            }
            throw error
        }

        do {
            let result = try await operation(PostProxy(proxy: proxy))
            await proxy.disconnect()
            return result
        } catch {
            await proxy.disconnect()
            throw error
        }
    }
}
