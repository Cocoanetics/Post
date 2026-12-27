#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import CPostAccess
import Foundation

/// Held through startup/connection. Descriptors detect substitutions during resolution;
/// exclusion of untrusted pathname writers protects SwiftMCP's subsequent pathname open.
/// Root, the caller and an explicitly pinned service owner remain trusted writers.
public final class TrustedPath {
    public let directory: String
    let descriptor: Int32
    private let descriptors: [Int32]

    init(directory: String, descriptors: [Int32]) {
        self.directory = directory
        self.descriptors = descriptors
        self.descriptor = descriptors.last!
    }

    deinit { for fd in descriptors.reversed() { close(fd) } }

    static func failure(_ operation: String, _ path: String, code: Int32 = errno) -> DaemonSocketError {
        .cannotInspect(path: path, reason: "\(operation): errno \(code) (\(String(cString: strerror(code)))). Check ownership, modes and daemon account group membership.")
    }

    static func same(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_uid == rhs.st_uid
            && lhs.st_gid == rhs.st_gid && lhs.st_mode == rhs.st_mode
    }

    static func checkACL(_ fd: Int32, path: String) throws {
        let result = post_acl_mutation(fd)
        guard result >= 0 else { throw failure("ACL inspection unavailable", path) }
        guard result == 0 else {
            throw DaemonSocketError.cannotInspect(path: path, reason: "ACL mutation grants are unsupported on protected paths; remove them before connecting or starting the daemon.")
        }
    }

    struct Operations {
        var chmod: (Int32, mode_t) -> Int32 = { fchmod($0, $1) }
        var chown: (Int32, uid_t, gid_t) -> Int32 = { fchown($0, $1, $2) }
        var boundary: (String, String) throws -> Void = { _, _ in }
    }

    /// Rejects arbitrary symlinks, including safe-looking aliases in a user's home.
    /// Only root-controlled platform aliases are expanded, through another full walk.
    static func walk(
        _ path: String, owners: Set<UInt32>, expectedUID: UInt32,
        group: UInt32? = nil, create: Bool = false, operations: Operations = Operations(),
        expansions: Int = 0
    ) throws -> TrustedPath {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(".."), expansions < 8 else {
            throw DaemonSocketError.cannotInspect(path: path, reason: "Require an absolute path without NUL, '..' or symlink loops.")
        }
        let components = path.split(separator: "/").map(String.init)
        var fds: [Int32] = []
        var created: [(Int32, String, stat)] = []
        var succeeded = false
        defer {
            if !succeeded {
                for (parent, name, identity) in created.reversed() {
                    var now = stat()
                    if fstatat(parent, name, &now, AT_SYMLINK_NOFOLLOW) == 0,
                       now.st_dev == identity.st_dev, now.st_ino == identity.st_ino {
                        _ = unlinkat(parent, name, AT_REMOVEDIR)
                    }
                }
                for fd in fds.reversed() { close(fd) }
            }
        }
        let root = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw failure("open", "/") }
        fds.append(root)
        var current = ""
        // Validate every directory, including root and the final directory.
        for index in 0...components.count {
            let fd = fds.last!
            let location = current.isEmpty ? "/" : current
            var parent = stat()
            guard fstat(fd, &parent) == 0 else { throw failure("fstat", location) }
            try operations.boundary("fstat", location)
            guard owners.contains(UInt32(parent.st_uid)) else {
                throw DaemonSocketError.directoryWrongOwner(path: location, owner: UInt32(parent.st_uid), expected: expectedUID)
            }
            try checkACL(fd, path: location)
            let writable = parent.st_mode & 0o022 != 0
            let sticky = parent.st_mode & 0o1000 != 0
            if writable && (!sticky || index == components.count) {
                throw DaemonSocketError.directoryWritableByOthers(path: location, mode: UInt32(parent.st_mode) & 0o7777)
            }
            if let group, parent.st_mode & 0o001 == 0 && !(parent.st_gid == group && parent.st_mode & 0o010 != 0) {
                throw DaemonSocketError.cannotInspect(path: location, reason: "adminGroup \(group) cannot traverse this directory. Give that group ownership and search permission (0750), or allow other search permission.")
            }
            guard index < components.count else { break }
            let name = components[index]
            let childPath = current + "/" + name
            var child = stat()
            var made = false
            if fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) != 0 {
                let code = errno
                guard code == ENOENT && create else { throw failure("fstatat", childPath, code: code) }
                guard mkdirat(fd, name, 0o700) == 0 else { throw failure("mkdirat", childPath) }
                guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure("fstatat created directory", childPath) }
                created.append((fd, name, child))
                made = true
            }
            try operations.boundary("lookup", childPath)
            if child.st_mode & S_IFMT == S_IFLNK {
                #if canImport(Darwin)
                let aliases = ["/var": "/private/var", "/tmp": "/private/tmp", "/etc": "/private/etc"]
                #else
                let aliases = ["/var/run": "/run"]
                #endif
                guard !writable, child.st_uid == 0, let target = aliases[childPath] else {
                    throw DaemonSocketError.cannotInspect(path: childPath, reason: "Untrusted directory symlink.")
                }
                var bytes = [CChar](repeating: 0, count: 4096)
                let count = readlinkat(fd, name, &bytes, bytes.count)
                guard count > 0, count < bytes.count else { throw failure("readlinkat", childPath) }
                let actual = String(decoding: bytes.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                // Linux commonly spells this relative to /var.
                let relativeSystemAlias = !childPath.dropFirst().contains("/") && actual == String(target.dropFirst())
                guard actual == target || relativeSystemAlias || (childPath == "/var/run" && actual == "../run") else {
                    throw DaemonSocketError.cannotInspect(path: childPath, reason: "Unexpected system alias target.")
                }
                let suffix = components.dropFirst(index + 1).joined(separator: "/")
                return try walk(target + (suffix.isEmpty ? "" : "/" + suffix), owners: owners,
                                expectedUID: expectedUID, group: group, create: create,
                                operations: operations, expansions: expansions + 1)
            }
            guard child.st_mode & S_IFMT == S_IFDIR else { throw DaemonSocketError.notADirectory(path: childPath) }
            // Sticky protects existing trusted-owned children, never an absent client entry.
            if writable && !owners.contains(UInt32(child.st_uid)) {
                throw DaemonSocketError.directoryWrongOwner(path: childPath, owner: UInt32(child.st_uid), expected: expectedUID)
            }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw failure("openat", childPath) }
            fds.append(next)
            try operations.boundary("open", childPath)
            var opened = stat()
            guard fstat(next, &opened) == 0 else { throw failure("fstat", childPath) }
            guard same(child, opened) else { throw failure("directory replaced", childPath, code: ESTALE) }
            if made {
                guard opened.st_uid == geteuid() else { throw failure("created directory owner", childPath, code: EPERM) }
                if let group {
                    guard operations.chown(next, geteuid(), group) == 0 else { throw failure("fchown", childPath) }
                }
                let mode: mode_t = group == nil ? 0o700 : 0o750
                guard operations.chmod(next, mode) == 0 else { throw failure("fchmod", childPath) }
                var applied = stat()
                guard fstat(next, &applied) == 0, applied.st_uid == geteuid(),
                      applied.st_mode & 0o7777 == mode, group.map({ applied.st_gid == $0 }) ?? true else {
                    throw failure("created directory ownership/mode", childPath, code: EPERM)
                }
            }
            current = childPath
        }
        succeeded = true
        return TrustedPath(directory: current.isEmpty ? "/" : current, descriptors: fds)
    }

    func entry(_ name: String) throws -> stat? {
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Self.failure("fstatat", directory + "/" + name)
        }
        return info
    }
}
