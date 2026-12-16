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
    static func withClient<T>(
        quiet: Bool = false,
        socketPath: String? = nil,
        bonjourAvailable: Bool = DaemonConnection.bonjourAvailable,
        _ operation: (PostProxy) async throws -> T
    ) async throws -> T {
        var stderrSaved: Int32 = -1
        var devNull: Int32 = -1

        if quiet {
            stderrSaved = dup(STDERR_FILENO)
            devNull = open("/dev/null", O_WRONLY)
            if devNull != -1 {
                dup2(devNull, STDERR_FILENO)
            }
        }

        defer {
            if quiet && stderrSaved != -1 {
                dup2(stderrSaved, STDERR_FILENO)
                close(stderrSaved)
                if devNull != -1 {
                    close(devNull)
                }
            }
        }

        let token = ProcessInfo.processInfo.resolvedPostAPIToken()
        let proxy = try await DaemonConnection.connect(socketPath: socketPath, bonjourAvailable: bonjourAvailable) { proxy in
            if let token {
                await proxy.setAccessTokenMeta(token)
            }
        }

        if quiet {
            try? await proxy.setLogLevel(.error)
        }

        defer {
            Task {
                await proxy.disconnect()
            }
        }

        return try await operation(PostProxy(proxy: proxy))
    }
}
