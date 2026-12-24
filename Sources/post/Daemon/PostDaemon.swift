import ArgumentParser
#if canImport(Darwin)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Logging
import PostServer
import SwiftMCP

/// The daemon's commands as the binary offers them when started as `postd`
/// (see `PostEntryPoint`): `postd start|stop|reload|status|run`, with a bare
/// `postd` starting the daemon in the background as it always has.
/// `post daemon …` reaches the same commands through `PostCLI.Daemon`.
struct PostDaemon: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: DaemonCommandLine.aliasName,
        abstract: "Post IMAP daemon",
        version: postVersion,
        subcommands: subcommands,
        defaultSubcommand: Start.self
    )

    static let subcommands: [ParsableCommand.Type] = [Start.self, Stop.self, Reload.self, Status.self, Run.self]
}

extension PostDaemon {
    struct Start: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Start the daemon")
        private static let daemonLogRelativePath = "clawd/mail-room/log/postd-idle.log"

        @Flag(name: .long, help: "Run the daemon in the foreground (the same as `run`).")
        var foreground: Bool = false

        func run() async throws {
            if foreground {
                try await Self.runForeground()
            } else {
                bootstrapDaemonLogging(level: .info)
                try launchDetachedProcess()
            }
        }

        private func launchDetachedProcess() throws {
            let process = Process()
            let executableURL = try ExecutablePathResolver.currentExecutableURL()
            process.executableURL = executableURL
            process.arguments = DaemonCommandLine.runArguments(forExecutable: executableURL)
            process.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

            let devNull = URL(fileURLWithPath: "/dev/null")
            process.standardInput = try? FileHandle(forReadingFrom: devNull)

            let logURL = Self.daemonLogURL
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                _ = FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            let logHandle = try? FileHandle(forWritingTo: logURL)
            _ = try? logHandle?.seekToEnd()

            process.standardOutput = logHandle
            process.standardError = logHandle

            try process.run()

            // Poll until the child writes its PID file (max ~3 s) so that
            // `postd status` immediately after `postd start` sees the daemon.
            let expectedPID = process.processIdentifier
            let maxAttempts = 30  // 30 × 100 ms = 3 s
            for _ in 0..<maxAttempts {
                if let writtenPID = try? PIDFileManager.readPID(), writtenPID == expectedPID {
                    break
                }
                usleep(100_000)  // 100 ms
            }

            let logger = Logger(label: "com.cocoanetics.Post.postd")
            logger.info("postd started in background (PID \(expectedPID)).")
        }

        static func runForeground() async throws {
            // Ignore SIGPIPE to prevent crashes on broken sockets and pipes
            signal(SIGPIPE, SIG_IGN)

            try PIDFileManager.ensureNotRunning()

            // Starts without any configured server too: the first login is stored through
            // the daemon (`post credential set`), which only the daemon may do (#71).
            let configuration = try PostServer.loadDaemonConfiguration()
            let adminGroupID = try configuration.adminGroup.map(ManagementAccessPolicy.resolveGroup)
            let trustedProxies = try ManagementAccessPolicy.resolveTrustedProxies(configuration.trustedProxies)

            #if canImport(OSLog)
            LoggingSystem.bootstrap { label in
                var handler = OSLogHandler(label: label)
                handler.logLevel = DaemonLogLevel.level(forLabel: label)
                return handler
            }
            #else
            // On Linux, log to stderr and let the process manager handle persistence
            // (systemd → journald, Docker → docker logs, manual → pipe to file).
            LoggingSystem.bootstrap { label in
                var handler = StreamLogHandler.standardError(label: label)
                handler.logLevel = DaemonLogLevel.level(forLabel: label)
                return handler
            }
            #endif
            let daemonLogger = Logger(label: "com.cocoanetics.Post.postd")

            let server = PostServer(
                configuration: configuration,
                managementAccess: ManagementAccessPolicy(
                    adminGroupID: adminGroupID, remoteAdmin: configuration.remoteAdmin,
                    trustedProxies: trustedProxies))

            // Plain-text passwords in ~/.post.json keep working, but only an explicit
            // `post credential import` moves them into the secret store (#73).
            if let warning = configuration.passwordsInFileWarning(store: server.secretStoreDisplayName) {
                daemonLogger.warning("\(warning)")
            }
            if configuration.remoteAdmin {
                Self.logRemoteAdmin(configuration: configuration, trustedProxies: trustedProxies, logger: daemonLogger)
            }
            var transports: [any Transport] = []

            do {
                let keyCount = try await server.primeAPIKeyScopes()
                daemonLogger.info("API key scopes authorized and loaded (\(keyCount) key(s)).")
            } catch {
                daemonLogger.error("Failed to authorize API key scopes at startup: \(String(describing: error))")
                #if canImport(Security)
                let hint = "Authorize post for \"Post API Keys\" and start again."
                #else
                let hint = "Fix the secret store and start again."
                #endif
                throw ValidationError(
                    """
                    Unable to access API key scopes in \(server.secretStoreDisplayName). \(hint)
                    Underlying error: \(error.localizedDescription)
                    """
                )
            }

            // The CLI's way in, on every platform (#77). Its path is resolved before anything
            // listens, so a path that does not fit sun_path stops the daemon with a clear message.
            let socketPath = try DaemonSocket.path(configuredPath: configuration.socketPath)
            try DaemonSocket.prepareDirectory(forSocketAt: socketPath)
            // Passwords and API keys travel over the socket: refuse a folder where another user
            // could put a socket of their own.
            try DaemonSocket.validateDirectory(forSocketAt: socketPath)
            // Only the daemon's user can connect (0600), or with "adminGroup" that group too (0660).
            let socketTransport = UnixSocketTransport(
                server: server, path: socketPath,
                mode: adminGroupID == nil ? 0o600 : 0o660, groupID: adminGroupID)

            // Other MCP clients: TCP with a Bonjour advertisement where Network.framework
            // exists, and HTTP+SSE when `httpPort` is set. Both require an API key once one
            // exists; with `remoteAdmin`, HTTP always requires one.
            #if canImport(Network)
            let tcpTransport: TCPBonjourTransport? = TCPBonjourTransport(server: server, instanceName: PostServer.Client.serverName)
            #else
            let tcpTransport: TCPBonjourTransport? = nil
            #endif

            do {
                try await socketTransport.start()
                transports.append(socketTransport)
                daemonLogger.info("MCP Unix socket listening on \(socketPath)")

                if let httpPort = configuration.httpPort {
                    let httpTransport = HTTPSSETransport(server: server, port: httpPort)
                    if configuration.remoteAdmin {
                        // Remote admin puts this port within reach of other machines: no request
                        // without a valid key gets to a tool, even while no API key exists (#82).
                        httpTransport.authorizationHandler = { token in server.authorizeHTTPRequest(token: token) }
                    }
                    try await httpTransport.start()
                    transports.append(httpTransport)
                    daemonLogger.info("MCP HTTP+SSE transport listening on http://\(ProcessInfo.processInfo.hostName):\(httpTransport.port)/sse")
                }

                if let tcpTransport {
                    try await tcpTransport.start()
                    transports.append(tcpTransport)
                    daemonLogger.info("MCP Server \(server.serverName) (\(server.serverVersion)) started with TCP+Bonjour service '\(PostServer.Client.serverName)'.")
                }

                try PIDFileManager.writeCurrentPID()
                daemonLogger.info("PID written to \(PIDFileManager.pidURL.path)")

                // Start configured IMAP IDLE watches (dedicated connections; does not interfere with primary).
                Task {
                    await server.startIdleWatches()
                }

                let signalHandler = SignalHandler(transports: transports, server: server)
                await signalHandler.setup()

                // Serve until a signal stops the transports or one of them fails for good;
                // then stop the others too.
                let served = transports
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await socketTransport.run() }
                    if let tcpTransport {
                        group.addTask { try await tcpTransport.run() }
                    }
                    defer { group.cancelAll() }
                    let firstToEnd: Result<Void?, any Error>
                    do {
                        firstToEnd = .success(try await group.next())
                    } catch {
                        firstToEnd = .failure(error)
                    }
                    for transport in served {
                        try? await transport.stop()
                    }
                    _ = try firstToEnd.get()
                }

                await server.shutdown()
                try? PIDFileManager.removePIDFile()
                daemonLogger.info("postd stopped.")
            } catch {
                for transport in transports {
                    try? await transport.stop()
                }
                await server.shutdown()
                try? PIDFileManager.removePIDFile()
                daemonLogger.error("postd failed: \(String(describing: error))")
                throw error
            }
        }

        private static var daemonLogURL: URL {
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(daemonLogRelativePath)
        }

        /// What `remoteAdmin` does with these settings, and what keeps it from working.
        private static func logRemoteAdmin(configuration: PostConfiguration, trustedProxies: [IPAddressRange], logger: Logger) {
            let proxies = trustedProxies.map(\.description).joined(separator: ", ")
            logger.notice("""
                Remote admin is on: every HTTP request needs an API key or admin key, and an admin key may \
                manage API keys and credentials over HTTPS through a trusted proxy (\(proxies.isEmpty ? "none" : proxies)).
                """)
            if configuration.httpPort == nil {
                logger.warning("\"remoteAdmin\" is set, but without \"httpPort\" there is no HTTP port to manage the daemon over.")
            }
            if trustedProxies.isEmpty {
                logger.warning("""
                    "remoteAdmin" is set, but "trustedProxies" is empty: management over HTTP needs a TLS-terminating \
                    proxy listed there and stays refused.
                    """)
            }
            logger.warning("""
                This version of the daemon cannot see an HTTP request's peer address or X-Forwarded-Proto yet \
                (Cocoanetics/SwiftMCP#381), so it cannot tell HTTPS through a trusted proxy from plain HTTP and \
                refuses management over HTTP.
                """)
        }
    }

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run the daemon in the foreground (for launchd, systemd or debugging)"
        )

        func run() async throws {
            try await Start.runForeground()
        }
    }

    struct Stop: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Stop a running daemon")

        func run() async throws {
            bootstrapDaemonLogging(level: .info)
            let logger = Logger(label: "com.cocoanetics.Post.postd")

            guard let pid = try PIDFileManager.readPID() else {
                logger.info("postd is not running (no PID file).")
                return
            }

            guard PIDFileManager.isDaemonProcess(pid) else {
                logger.warning("Stale PID file found for PID \(pid) (not a postd process). Removing it.")
                try PIDFileManager.removePIDFile()
                return
            }

            guard kill(pid, SIGTERM) == 0 else {
                throw ValidationError("Failed to send SIGTERM to PID \(pid): \(String(cString: strerror(errno)))")
            }

            logger.info("Sent SIGTERM to postd (PID \(pid)).")

            for _ in 0..<50 {
                if !PIDFileManager.isProcessRunning(pid) {
                    break
                }
                usleep(100_000)
            }

            if PIDFileManager.isProcessRunning(pid) {
                logger.warning("postd is still shutting down.")
            } else {
                try PIDFileManager.removePIDFile()
                logger.info("postd stopped.")
            }
        }
    }

    struct Reload: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Reload configuration (send SIGHUP)")

        func run() async throws {
            bootstrapDaemonLogging(level: .info)
            let logger = Logger(label: "com.cocoanetics.Post.postd")

            guard let pid = try PIDFileManager.readPID() else {
                logger.info("postd is not running (no PID file).")
                throw ExitCode.failure
            }

            guard PIDFileManager.isDaemonProcess(pid) else {
                logger.warning("Stale PID file found for PID \(pid) (not a postd process).")
                try PIDFileManager.removePIDFile()
                throw ExitCode.failure
            }

            guard kill(pid, SIGHUP) == 0 else {
                throw ValidationError("Failed to send SIGHUP to PID \(pid): \(String(cString: strerror(errno)))")
            }

            logger.info("Sent SIGHUP to postd (PID \(pid)). Configuration will be reloaded.")
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show daemon status")

        func run() async throws {
            bootstrapDaemonLogging(level: .info)
            let logger = Logger(label: "com.cocoanetics.Post.postd")

            defer { Self.reportSocket(logger: logger) }

            guard let pid = try PIDFileManager.readPID() else {
                logger.info("postd is not running.")
                return
            }

            if PIDFileManager.isDaemonProcess(pid) {
                logger.info("postd is running (PID \(pid)).")
            } else {
                logger.warning("postd is not running (stale PID file for PID \(pid)).")
            }
        }

        /// The socket the daemon listens on and the CLI connects to, and whether it is there.
        private static func reportSocket(logger: Logger) {
            do {
                let path = try DaemonSocket.resolvedPath()
                var info = stat()
                let isSocket = lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK
                logger.info("Socket: \(path)\(isSocket ? "" : " (not present)")")
            } catch {
                logger.warning("Socket: \(error.localizedDescription)")
            }
        }
    }
}

enum ExecutablePathResolver {
    static func currentExecutableURL(
        bundleExecutableURL: URL? = Bundle.main.executableURL,
        argv0: String = CommandLine.arguments.first ?? "post",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath
    ) throws -> URL {
        let fileManager = FileManager.default

        if let bundleExecutableURL,
           bundleExecutableURL.path.hasPrefix("/"),
           fileManager.isExecutableFile(atPath: bundleExecutableURL.path)
        {
            return bundleExecutableURL.standardizedFileURL
        }

        let executableURL = resolveExecutableURL(
            argv0: argv0,
            pathEnvironment: environment["PATH"],
            currentDirectoryPath: currentDirectoryPath,
            fileManager: fileManager
        )

        guard let executableURL else {
            throw ValidationError("Unable to locate the current post executable for background relaunch.")
        }

        return executableURL
    }

    static func resolveExecutableURL(
        argv0: String,
        pathEnvironment: String?,
        currentDirectoryPath: String,
        fileManager: FileManager = .default
    ) -> URL? {
        if argv0.hasPrefix("/") {
            return executableURLIfPresent(at: URL(fileURLWithPath: argv0), fileManager: fileManager)
        }

        if argv0.contains("/") {
            let baseURL = URL(fileURLWithPath: currentDirectoryPath, isDirectory: true)
            return executableURLIfPresent(at: baseURL.appendingPathComponent(argv0), fileManager: fileManager)
        }

        guard let pathEnvironment else {
            return nil
        }

        for directory in pathEnvironment.split(separator: ":").map(String.init) where !directory.isEmpty {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(argv0)
            if let resolved = executableURLIfPresent(at: candidate, fileManager: fileManager) {
                return resolved
            }
        }

        return nil
    }

    private static func executableURLIfPresent(at url: URL, fileManager: FileManager) -> URL? {
        let standardizedURL = url.standardizedFileURL
        guard fileManager.isExecutableFile(atPath: standardizedURL.path) else {
            return nil
        }
        return standardizedURL
    }
}

enum PIDFileManager {
    static var pidURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".post.pid")
    }

    static func ensureNotRunning() throws {
        guard let pid = try readPID() else {
            return
        }

        if isDaemonProcess(pid) {
            throw ValidationError("postd is already running (PID \(pid)).")
        }

        try removePIDFile()
    }

    static func writeCurrentPID() throws {
        let pid = Int(getpid())
        let data = "\(pid)\n".data(using: .utf8) ?? Data()
        try data.write(to: pidURL, options: .atomic)
    }

    static func readPID() throws -> Int32? {
        guard FileManager.default.fileExists(atPath: pidURL.path) else {
            return nil
        }

        let raw = try String(contentsOf: pidURL, encoding: .utf8)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(trimmed) else {
            return nil
        }

        return pid
    }

    static func removePIDFile() throws {
        if FileManager.default.fileExists(atPath: pidURL.path) {
            try FileManager.default.removeItem(at: pidURL)
        }
    }

    static func isProcessRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else {
            return false
        }

        if kill(pid, 0) == 0 {
            return true
        }

        return errno == EPERM
    }

    /// Confirms `pid` both exists and is actually running the Post daemon.
    ///
    /// PIDs are reused across reboots, so a PID file left over from a previous run can end up
    /// pointing at an unrelated process. `kill(pid, 0)` alone can't tell the two apart, so this
    /// also checks the target's executable name and its command line before the PID is trusted
    /// or signalled.
    ///
    /// The executable name alone no longer decides it: one `post` binary is both the CLI and
    /// the daemon, and the kernel reports a daemon started through the `postd` symlink under
    /// the symlink's target, `post`. So the command line must be one that runs the daemon
    /// (`post daemon run`, `postd start --foreground`, …), which a CLI invocation such as
    /// `post list` that happens to have the stale PID is not.
    static func isDaemonProcess(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else {
            return false
        }

        guard let path = executablePath(forPID: pid) else {
            return false
        }

        let executableName = URL(fileURLWithPath: path).lastPathComponent
        guard DaemonCommandLine.executableNames.contains(executableName) else {
            return false
        }

        guard let arguments = arguments(forPID: pid) else {
            // Unreadable command line: trust only a binary that is itself named `postd`,
            // which can be nothing but the daemon (or a pre-merge install of it).
            return executableName == DaemonCommandLine.aliasName
        }

        return DaemonCommandLine.runsDaemon(arguments)
    }

    #if canImport(Darwin)
    private static func executablePath(forPID pid: Int32) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE (4 * MAXPATHLEN); the macro itself isn't importable.
        var buffer = [CChar](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else {
            return nil
        }
        return String(decoding: buffer[0..<Int(length)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The process's `argv`, read with `KERN_PROCARGS2`: an `Int32` argc, the executable path,
    /// NUL padding, then argc NUL-terminated arguments.
    static func arguments(forPID pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }

        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var index = MemoryLayout<Int32>.size

        // Skip the executable path and the NULs that pad it.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }

        var arguments: [String] = []
        while arguments.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }

        return arguments.count == argc ? arguments : nil
    }
    #else
    private static func executablePath(forPID pid: Int32) -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else {
            return nil
        }

        return strippingDeletedSuffix(from: target)
    }

    /// The process's `argv` from `/proc/<pid>/cmdline`, whose arguments end in NUL each.
    static func arguments(forPID pid: Int32) -> [String]? {
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline"), !data.isEmpty else {
            return nil
        }

        var parts = data.split(separator: 0, omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true {
            parts.removeLast()
        }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }
    #endif

    /// If the on-disk binary was removed or replaced since exec (e.g. during an upgrade),
    /// Linux's `/proc/<pid>/exe` readlink appends " (deleted)" to the real path. Strip it so
    /// identity checks still match the genuine, still-running executable.
    static func strippingDeletedSuffix(from path: String) -> String {
        let deletedSuffix = " (deleted)"
        guard path.hasSuffix(deletedSuffix) else {
            return path
        }
        return String(path.dropLast(deletedSuffix.count))
    }
}

/// The log level of each logger in the running daemon.
enum DaemonLogLevel {
    /// SwiftMCP's loggers, whose `.trace` output is every message on the wire.
    static let swiftMCPLabelPrefix = "com.cocoanetics.SwiftMCP"

    /// Post's own loggers log everything (OSLog and journald filter further). SwiftMCP's
    /// transports trace each JSON-RPC message in full, which would put passwords sent to
    /// `setCredential`, OAuth tokens, new API keys and every client's access token into the
    /// log, so they stop at `.debug`.
    static func level(forLabel label: String) -> Logger.Level {
        label.hasPrefix(swiftMCPLabelPrefix) ? .debug : .trace
    }
}

func bootstrapDaemonLogging(level: Logger.Level) {
    LoggingSystem.bootstrap { label in
        var handler = StreamLogHandler.standardError(label: label)
        handler.logLevel = level
        return handler
    }
}
