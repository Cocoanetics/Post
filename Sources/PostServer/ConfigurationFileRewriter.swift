#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// Removes plain-text passwords from `~/.post.json` after they were moved into the secret
/// store (`post credential import`, #73).
///
/// The file is edited as a `JSONSerialization` tree, not through `Codable`, so keys Post
/// does not know survive. Before the new file goes in place, the old one is copied to
/// `<file>.bak` next to the configured path. A symlinked configuration is written through
/// to its target, so the link stays a link. Both files keep the original file's
/// permissions, and both are written atomically (a temporary file renamed over the old one).
public enum ConfigurationFileRewriter {
    public struct Result: Sendable, Equatable {
        /// The file that was replaced: the configured path, or its target if that is a symlink.
        public let writtenFile: URL
        /// The copy of the previous contents.
        public let backupFile: URL
    }

    public enum RewriteError: Error, LocalizedError, Equatable {
        case notAnObject(String)
        case changedDuringImport(String)
        case posix(operation: String, path: String, code: Int32)

        public var errorDescription: String? {
            switch self {
            case .notAnObject(let path):
                return "\(path) does not hold a JSON object."
            case .changedDuringImport(let path):
                return "\(path) changed while the passwords were being imported; it was left as it is. Run the import again."
            case .posix(let operation, let path, let code):
                return "Could not \(operation) \(path): \(String(cString: strerror(code)))."
            }
        }
    }

    /// The JSON serialization options for the rewritten file: stable, readable, and without
    /// `\/` in `command` paths.
    public static let writingOptions: JSONSerialization.WritingOptions = [
        .prettyPrinted, .sortedKeys, .withoutEscapingSlashes,
    ]

    /// `data` with the `password` of the named logins removed. Every other key is kept.
    ///
    /// - Parameter logins: Per server ID, which logins lose their password:
    ///   `.imap` is `servers.<id>.credentials`, `.smtp` is `servers.<id>.smtp.credentials`.
    public static func removingPasswords(
        from data: Data, logins: [String: Set<CredentialProtocol>], path: String = "~/.post.json"
    ) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RewriteError.notAnObject(path)
        }
        if var servers = root["servers"] as? [String: Any] {
            for (id, protocols) in logins {
                guard var server = servers[id] as? [String: Any] else { continue }
                if protocols.contains(.imap), var credentials = server["credentials"] as? [String: Any] {
                    credentials.removeValue(forKey: "password")
                    server["credentials"] = credentials
                }
                if protocols.contains(.smtp), var smtp = server["smtp"] as? [String: Any],
                   var credentials = smtp["credentials"] as? [String: Any] {
                    credentials.removeValue(forKey: "password")
                    smtp["credentials"] = credentials
                    server["smtp"] = smtp
                }
                servers[id] = server
            }
            root["servers"] = servers
        }
        var output = try JSONSerialization.data(withJSONObject: root, options: writingOptions)
        output.append(contentsOf: Array("\n".utf8))
        return output
    }

    /// Replaces the configuration file with `newContents`, after writing its current contents
    /// to `<fileURL>.bak`.
    ///
    /// - Parameters:
    ///   - fileURL: The configured path, such as `~/.post.json`; may be a symlink.
    ///   - newContents: The new file.
    ///   - expectedContents: What the file held when `newContents` was made from it. If the
    ///     file holds something else now, nothing is written.
    @discardableResult
    public static func replace(
        _ fileURL: URL, with newContents: Data, expectedContents: Data
    ) throws -> Result {
        let target = try resolvedTarget(of: fileURL)
        let current = try Data(contentsOf: target)
        guard current == expectedContents else {
            throw RewriteError.changedDuringImport(fileURL.path)
        }
        let mode = try permissions(of: target)

        let backup = URL(fileURLWithPath: fileURL.path + ".bak")
        try atomicWrite(current, to: backup, mode: mode)
        try atomicWrite(newContents, to: target, mode: mode)
        return Result(writtenFile: target, backupFile: backup)
    }

    /// The file a path finally names: itself, or the target of its symlinks.
    static func resolvedTarget(of fileURL: URL) throws -> URL {
        guard let resolved = realpath(fileURL.path, nil) else {
            throw RewriteError.posix(operation: "resolve", path: fileURL.path, code: errno)
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved))
    }

    /// The permission bits of a file (`st_mode & 07777`).
    static func permissions(of fileURL: URL) throws -> mode_t {
        var info = stat()
        guard stat(fileURL.path, &info) == 0 else {
            throw RewriteError.posix(operation: "read the permissions of", path: fileURL.path, code: errno)
        }
        return info.st_mode & mode_t(0o7777)
    }

    /// Writes `data` to a new file next to `destination` with exactly `mode`, flushes it, and
    /// renames it over `destination`. Readers see either the old file or the whole new one,
    /// and the new file never has a wider mode than `mode`, not even briefly.
    static func atomicWrite(_ data: Data, to destination: URL, mode: mode_t) throws {
        let folder = destination.deletingLastPathComponent().path
        let temporary = folder + "/." + destination.lastPathComponent + ".tmp-" + UUID().uuidString
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL, mode & mode_t(0o600))
        guard descriptor >= 0 else {
            throw RewriteError.posix(operation: "create", path: temporary, code: errno)
        }
        var succeeded = false
        defer {
            if !succeeded {
                unlink(temporary)
            }
        }

        do {
            defer { close(descriptor) }
            // The umask may have narrowed the mode given to open(); set it exactly.
            guard fchmod(descriptor, mode) == 0 else {
                throw RewriteError.posix(operation: "set the permissions of", path: temporary, code: errno)
            }
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                var offset = 0
                while offset < buffer.count {
                    let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw RewriteError.posix(operation: "write", path: temporary, code: errno)
                    }
                    offset += written
                }
            }
            guard fsync(descriptor) == 0 else {
                throw RewriteError.posix(operation: "flush", path: temporary, code: errno)
            }
        }

        guard rename(temporary, destination.path) == 0 else {
            throw RewriteError.posix(operation: "replace", path: destination.path, code: errno)
        }
        succeeded = true
    }
}
