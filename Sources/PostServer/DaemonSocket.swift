#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// Where the daemon's Unix-domain socket lives. The daemon listens there and the CLI
/// connects there first, so both take the path from here.
///
/// The path, in this order:
/// 1. `socketPath` in `~/.post.json` (a leading `~` is the home folder), such as
///    `/run/post/postd.sock` for a system service;
/// 2. on Linux, `$XDG_RUNTIME_DIR/post/postd.sock` when `XDG_RUNTIME_DIR` is set;
/// 3. `~/.post/postd.sock`.
///
/// A socket path must fit `sockaddr_un.sun_path`: 103 bytes on Apple platforms,
/// 107 on Linux. The default paths stay well below that.
public enum DaemonSocket {
    /// The socket's file name in the default locations.
    public static let fileName = "postd.sock"

    /// The folder, under the home folder, of the last-resort default location.
    public static let homeFolderName = ".post"

    /// The longest socket path in bytes (UTF-8) that fits `sun_path` with its NUL.
    public static var maximumPathLength: Int {
        #if canImport(Darwin)
        return 103
        #else
        return 107
        #endif
    }

    /// Whether the platform keeps per-user runtime files in `$XDG_RUNTIME_DIR`.
    public static var usesXDGRuntimeDirectory: Bool {
        #if os(Linux)
        return true
        #else
        return false
        #endif
    }

    /// The socket path for the given settings, without touching the file system.
    ///
    /// - Parameters:
    ///   - configuredPath: `socketPath` from `~/.post.json`, if set.
    ///   - environment: The process environment (for `XDG_RUNTIME_DIR`).
    ///   - homeDirectory: The user's home folder.
    ///   - usesXDGRuntimeDirectory: Whether `XDG_RUNTIME_DIR` is consulted (Linux).
    /// - Throws: `DaemonSocketError.relativePath` for a configured path that is not
    ///   absolute, `.pathTooLong` for one that does not fit `sun_path`.
    public static func path(
        configuredPath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        usesXDGRuntimeDirectory: Bool = DaemonSocket.usesXDGRuntimeDirectory
    ) throws -> String {
        let path: String
        if let configured = configuredPath?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
            path = try expand(configured, homeDirectory: homeDirectory)
        } else if usesXDGRuntimeDirectory,
                  let runtime = environment["XDG_RUNTIME_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  runtime.hasPrefix("/") {
            path = URL(fileURLWithPath: runtime, isDirectory: true)
                .appendingPathComponent("post", isDirectory: true)
                .appendingPathComponent(fileName)
                .path
        } else {
            path = homeDirectory
                .appendingPathComponent(homeFolderName, isDirectory: true)
                .appendingPathComponent(fileName)
                .path
        }

        try validateLength(path)
        return path
    }

    /// The socket path from `~/.post.json` and the environment. Reads only the
    /// `socketPath` key, so it works without any configured mail account.
    public static func resolvedPath(
        configurationFile: URL = PostConfiguration.defaultFileURL
    ) throws -> String {
        try path(configuredPath: PostConfiguration.socketPathSetting(in: configurationFile))
    }

    /// Throws `DaemonSocketError.pathTooLong` when `path` does not fit `sun_path`.
    public static func validateLength(_ path: String, limit: Int = DaemonSocket.maximumPathLength) throws {
        let length = path.utf8.count
        guard length <= limit else {
            throw DaemonSocketError.pathTooLong(path: path, length: length, limit: limit)
        }
    }

    /// Creates the socket's parent folder, readable only by its owner (`0700`), if it
    /// does not exist. An existing folder is left as it is: a system service's
    /// `RuntimeDirectory=` is set up by systemd.
    public static func prepareDirectory(forSocketAt path: String) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw DaemonSocketError.notADirectory(path: directory.path)
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw DaemonSocketError.cannotCreateDirectory(path: directory.path, reason: error.localizedDescription)
        }
    }

    /// Refuses a socket folder that lets someone other than the daemon's user or root put
    /// a file there: one writable by group or others (a sticky bit does not excuse it, since
    /// another user could still create the socket before the daemon does), or one owned by
    /// another user. Passwords travel over the socket, so the daemon checks this before it
    /// listens. The default folders, created `0700`, pass.
    ///
    /// - Parameter ownerUID: The daemon's effective user ID.
    public static func validateDirectory(forSocketAt path: String, ownerUID: UInt32 = UInt32(geteuid())) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        var info = stat()
        guard stat(directory, &info) == 0 else {
            throw DaemonSocketError.cannotInspect(path: directory, reason: String(cString: strerror(errno)))
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            throw DaemonSocketError.notADirectory(path: directory)
        }
        let owner = UInt32(info.st_uid)
        guard owner == ownerUID || owner == 0 else {
            throw DaemonSocketError.directoryWrongOwner(path: directory, owner: owner, expected: ownerUID)
        }
        let mode = UInt32(info.st_mode) & 0o7777
        guard mode & 0o022 == 0 else {
            throw DaemonSocketError.directoryWritableByOthers(path: directory, mode: mode)
        }
    }

    /// Refuses to talk to a socket that may have been planted: the file at `path` must be a
    /// socket owned by the current user or root (checked with `lstat`, so a symbolic link is
    /// refused too). The CLI checks this before it sends a password or manages API keys.
    ///
    /// - Parameter currentUID: The calling process's effective user ID.
    public static func verifySocketOwner(at path: String, currentUID: UInt32 = UInt32(geteuid())) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            if code == ENOENT {
                throw DaemonSocketError.socketMissing(path: path)
            }
            throw DaemonSocketError.cannotInspect(path: path, reason: String(cString: strerror(code)))
        }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else {
            throw DaemonSocketError.notASocket(path: path)
        }
        let owner = UInt32(info.st_uid)
        guard owner == currentUID || owner == 0 else {
            throw DaemonSocketError.socketWrongOwner(path: path, owner: owner, expected: currentUID)
        }
    }

    private static func expand(_ path: String, homeDirectory: URL) throws -> String {
        var expanded = path
        if expanded == "~" {
            expanded = homeDirectory.path
        } else if expanded.hasPrefix("~/") {
            expanded = homeDirectory.appendingPathComponent(String(expanded.dropFirst(2))).path
        }
        guard expanded.hasPrefix("/") else {
            throw DaemonSocketError.relativePath(path: path)
        }
        return expanded
    }
}

public enum DaemonSocketError: Error, LocalizedError, Equatable, Sendable {
    case pathTooLong(path: String, length: Int, limit: Int)
    case relativePath(path: String)
    case notADirectory(path: String)
    case cannotCreateDirectory(path: String, reason: String)
    case cannotInspect(path: String, reason: String)
    case directoryWritableByOthers(path: String, mode: UInt32)
    case directoryWrongOwner(path: String, owner: UInt32, expected: UInt32)
    case socketMissing(path: String)
    case notASocket(path: String)
    case socketWrongOwner(path: String, owner: UInt32, expected: UInt32)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path, let length, let limit):
            return """
                The daemon socket path \(path) is \(length) bytes long; this platform allows at most \(limit). \
                Set a shorter "socketPath" in ~/.post.json.
                """
        case .relativePath(let path):
            return "The \"socketPath\" in ~/.post.json must be an absolute path (or start with ~/), not \(path)."
        case .notADirectory(let path):
            return "The daemon socket's folder \(path) exists and is not a folder."
        case .cannotCreateDirectory(let path, let reason):
            return "Could not create the daemon socket's folder \(path): \(reason)"
        case .cannotInspect(let path, let reason):
            return "Could not inspect \(path): \(reason)"
        case .directoryWritableByOthers(let path, let mode):
            return """
                Refusing to listen in \(path): its mode \(String(mode, radix: 8)) lets other users create files there \
                (a sticky bit does not prevent that), so they could put their own socket in the daemon's place. \
                Run `chmod go-w \(path)` or set "socketPath" in ~/.post.json to a folder only you can write to.
                """
        case .directoryWrongOwner(let path, let owner, let expected):
            return """
                Refusing to listen in \(path): it belongs to user \(owner), not to the daemon's user (\(expected)) or root. \
                Set "socketPath" in ~/.post.json to a folder of your own.
                """
        case .socketMissing(let path):
            return """
                The Post daemon is not running: there is no socket at \(path). Managing API keys and credentials \
                needs the daemon; start it with `post daemon start`, or check "socketPath" in ~/.post.json.
                """
        case .notASocket(let path):
            return "Refusing to use \(path): it is not a socket (symbolic links are not followed)."
        case .socketWrongOwner(let path, let owner, let expected):
            return """
                Refusing to use the daemon socket \(path): it belongs to user \(owner), not to you (\(expected)) or root, \
                so it may not be your daemon. Nothing was sent.
                """
        }
    }
}
