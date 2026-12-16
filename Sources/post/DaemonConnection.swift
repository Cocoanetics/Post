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

/// A way the CLI can reach the daemon.
enum DaemonEndpoint: Equatable, Sendable {
    /// The daemon's local Unix socket (see `DaemonSocket`).
    case unixSocket(path: String)
    /// TCP to a daemon found through Bonjour, on this Mac or another one on the network.
    case bonjour(instanceName: String)

    var serverConfig: MCPServerConfig {
        switch self {
        case .unixSocket(let path):
            return .unix(config: MCPServerUnixConfig(path: path))
        case .bonjour(let instanceName):
            return .tcp(config: MCPServerTcpConfig(instanceName: instanceName))
        }
    }
}

enum DaemonConnectionError: Error, LocalizedError {
    /// Nothing answered on the socket and there is no other way to the daemon.
    case notRunning(socketPath: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .notRunning(let socketPath, let reason):
            return """
                The Post daemon is not reachable on \(socketPath) (\(reason)). \
                Start it with `post daemon start`, or check "socketPath" in ~/.post.json.
                """
        }
    }
}

/// How the CLI connects to the daemon: over the local Unix socket first, and only where
/// no socket answers, on platforms with Network.framework, through Bonjour over TCP.
enum DaemonConnection {
    static var bonjourAvailable: Bool {
        #if canImport(Network)
        return true
        #else
        return false
        #endif
    }

    /// The endpoints to try, in order: the socket (when its path resolved), then Bonjour
    /// (where available).
    static func endpoints(
        socketPath: String?,
        bonjourAvailable: Bool = DaemonConnection.bonjourAvailable,
        instanceName: String = PostProxy.serverName
    ) -> [DaemonEndpoint] {
        var endpoints: [DaemonEndpoint] = []
        if let socketPath {
            endpoints.append(.unixSocket(path: socketPath))
        }
        if bonjourAvailable {
            endpoints.append(.bonjour(instanceName: instanceName))
        }
        return endpoints
    }

    /// Whether `error`, from connecting to an endpoint, means nothing answered there, so the
    /// next endpoint may be tried. An error from a daemon that did answer (a refused API
    /// key, a failed handshake) is final: falling back would only reach the same daemon.
    static func isNoAnswer(_ error: any Error) -> Bool {
        switch error as? UnixSocketError {
        case .connectionFailed?, .pathTooLong?:
            return true
        default:
            return false
        }
    }

    /// Connects to the daemon and returns the connected proxy.
    ///
    /// - Parameters:
    ///   - socketPath: The socket to try first; by default the one `DaemonSocket` resolves.
    ///   - configure: Sets up each proxy (access token, notification handlers) before it connects.
    static func connect(
        socketPath: String? = nil,
        bonjourAvailable: Bool = DaemonConnection.bonjourAvailable,
        configure: (MCPServerProxy) async -> Void = { _ in }
    ) async throws -> MCPServerProxy {
        let resolvedSocketPath: String?
        if let socketPath {
            resolvedSocketPath = socketPath
        } else {
            do {
                resolvedSocketPath = try DaemonSocket.resolvedPath()
            } catch {
                // A socket path the daemon could not listen on either: try Bonjour if we can.
                guard bonjourAvailable else { throw error }
                resolvedSocketPath = nil
            }
        }

        let endpoints = endpoints(socketPath: resolvedSocketPath, bonjourAvailable: bonjourAvailable)
        var lastError: (any Error)?

        for (index, endpoint) in endpoints.enumerated() {
            let proxy = MCPServerProxy(config: endpoint.serverConfig)
            await configure(proxy)
            do {
                try await proxy.connect()
                return proxy
            } catch {
                await proxy.disconnect()
                let isLast = index == endpoints.count - 1
                guard !isLast, isNoAnswer(error) else {
                    lastError = error
                    break
                }
                lastError = error
            }
        }

        if let lastError, let socketPath = resolvedSocketPath, !bonjourAvailable, isNoAnswer(lastError) {
            throw DaemonConnectionError.notRunning(socketPath: socketPath, reason: describe(lastError))
        }
        throw lastError ?? DaemonConnectionError.notRunning(socketPath: resolvedSocketPath ?? "?", reason: "no endpoint")
    }

    private static func describe(_ error: any Error) -> String {
        if case .connectionFailed(_, let code)? = error as? UnixSocketError {
            return String(cString: strerror(code))
        }
        return error.localizedDescription
    }
}
