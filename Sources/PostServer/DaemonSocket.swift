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
        for value in [configuredPath].compactMap({ $0 }) {
            guard !value.utf8.contains(0), !value.split(separator: "/").contains("..") else {
                throw DaemonSocketError.relativePath(path: value)
            }
        }
        let path: String
        if let configured = configuredPath?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
            path = try expand(configured, homeDirectory: homeDirectory)
        } else if usesXDGRuntimeDirectory,
                  let runtime = environment["XDG_RUNTIME_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  runtime.hasPrefix("/") {
            guard !runtime.utf8.contains(0), !runtime.split(separator: "/").contains("..") else {
                throw DaemonSocketError.relativePath(path: runtime)
            }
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

        _ = try splitPath(path)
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

    /// Creates missing components with explicit owner-only or group-search modes,
    /// independent of umask. Existing paths are validated without mutation.
    public static func prepareDirectory(forSocketAt path: String, groupID: UInt32? = nil) throws {
        _ = try trustedDirectory(for: path, groupID: groupID, create: true)
    }

    public static func validateDirectory(forSocketAt path: String, ownerUID: UInt32 = UInt32(geteuid())) throws {
        _ = try trustedDirectory(for: path, ownerUID: ownerUID)
    }

    static func trustedDirectory(
        for path: String, ownerUID: UInt32 = UInt32(geteuid()), groupID: UInt32? = nil,
        create: Bool = false, operations: TrustedPath.Operations = .init()
    ) throws -> TrustedPath {
        let parts = try splitPath(path)
        return try TrustedPath.walk(parts.directory, owners: [0, ownerUID], expectedUID: ownerUID,
                                    group: groupID, create: create, operations: operations)
    }

    static func splitPath(_ path: String) throws -> (directory: String, name: String) {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains(".."),
              !path.hasSuffix("/"), let slash = path.lastIndex(of: "/") else {
            throw DaemonSocketError.relativePath(path: path)
        }
        return (slash == path.startIndex ? "/" : String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    /// The caller must retain this context until SwiftMCP finishes connecting.
    public static func validatedEndpoint(
        at path: String, socketOwner: SocketOwner? = nil, currentUID: UInt32 = UInt32(geteuid())
    ) throws -> TrustedPath {
        try validatedEndpoint(at: path, socketOwner: socketOwner, currentUID: currentUID, operations: .init())
    }

    static func validatedEndpoint(
        at path: String, socketOwner: SocketOwner?, currentUID: UInt32, operations: TrustedPath.Operations
    ) throws -> TrustedPath {
        try validateLength(path)
        let parts = try splitPath(path)
        let pin = try socketOwner?.uid()
        let owners: Set<UInt32> = [0, currentUID, pin ?? currentUID]
        let first = try TrustedPath.walk(parts.directory, owners: owners, expectedUID: currentUID, operations: operations)
        let canonical = first.directory + (first.directory == "/" ? "" : "/") + parts.name
        try validateLength(canonical)
        // Rewalk the canonical path that the dependency will actually use.
        let context = try TrustedPath.walk(first.directory, owners: owners, expectedUID: currentUID, operations: operations)
        guard let info = try context.entry(parts.name) else { throw DaemonSocketError.socketMissing(path: path) }
        guard info.st_mode & S_IFMT == S_IFSOCK else { throw DaemonSocketError.notASocket(path: path) }
        let owner = UInt32(info.st_uid)
        guard pin.map({ owner == $0 }) ?? (owner == 0 || owner == currentUID) else {
            throw DaemonSocketError.socketWrongOwner(path: path, owner: owner, expected: pin ?? currentUID)
        }
        try operations.boundary("endpoint", canonical)
        guard let checked = try context.entry(parts.name), TrustedPath.same(info, checked) else {
            throw TrustedPath.failure("endpoint replaced during inspection", path, code: ESTALE)
        }
        return context
    }

    public static func verifySocketOwner(at path: String, currentUID: UInt32 = UInt32(geteuid())) throws {
        _ = try validatedEndpoint(at: path, currentUID: currentUID)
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
                Set "socketPath" in ~/.post.json to a folder of your own. A client trusting a service account must set "socketOwner".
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
                Refusing to use the daemon socket \(path): owner UID \(owner) does not match expected daemon ownership (\(expected)). \
                Set client-only "socketOwner" for a trusted service account. Nothing was sent.
                """
        }
    }
}

extension DaemonSocket {
    /// Immutable validation of preexisting paths, also used by the production startup helper.
    public static func prepareStartup(at path: String, groupID: UInt32?) throws -> TrustedPath {
        let prepared = try trustedDirectory(for: path, groupID: groupID, create: true)
        let canonical = prepared.directory + (prepared.directory == "/" ? "" : "/") + (try splitPath(path).name)
        try validateLength(canonical)
        let context = try trustedDirectory(for: canonical, groupID: groupID)
        var before = stat()
        var after = stat()
        guard fstat(prepared.descriptor, &before) == 0, fstat(context.descriptor, &after) == 0,
              TrustedPath.same(before, after) else {
            throw TrustedPath.failure("startup directory replaced", path, code: ESTALE)
        }
        let name = try splitPath(path).name
        if let info = try context.entry(name) {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw DaemonSocketError.notASocket(path: path) }
            guard info.st_uid == geteuid() else {
                throw DaemonSocketError.socketWrongOwner(path: path, owner: UInt32(info.st_uid), expected: UInt32(geteuid()))
            }
        }
        return context
    }

    public static func validateStartedEndpoint(at path: String, context: TrustedPath, groupID: UInt32?) throws {
        let name = try splitPath(path).name
        // Check the route that the transport used as well as the held directory.
        let fresh = try trustedDirectory(for: path, groupID: groupID)
        var heldInfo = stat()
        var freshInfo = stat()
        guard fstat(context.descriptor, &heldInfo) == 0, fstat(fresh.descriptor, &freshInfo) == 0,
              TrustedPath.same(heldInfo, freshInfo), let info = try context.entry(name),
              info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
              groupID.map({ info.st_gid == $0 }) ?? true,
              info.st_mode & 0o7777 == (groupID == nil ? 0o600 : 0o660) else {
            throw TrustedPath.failure("post-start endpoint ownership/type/mode", path, code: EPERM)
        }
    }
}
