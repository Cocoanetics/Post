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
    /// socket must be one the current user or root owns, so a socket planted by another user
    /// never receives a password. No API key is sent: the daemon authorizes management on the
    /// caller's user, which the kernel reports.
    static func withManagementClient<T>(
        socketPath: String? = nil,
        _ operation: (PostProxy) async throws -> T
    ) async throws -> T {
        let path = try socketPath ?? DaemonSocket.resolvedPath()
        try DaemonSocket.verifySocketOwner(at: path)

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
