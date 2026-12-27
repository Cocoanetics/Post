#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

extension PostConfiguration {
    static func verifiedClientSocketSettings(
        in file: URL, afterOpen: () throws -> Void = {}
    ) throws -> ClientSocketSettings {
        let parts = try DaemonSocket.splitPath(file.path)
        let parent = try TrustedPath.walk(parts.directory, owners: [0, UInt32(geteuid())], expectedUID: UInt32(geteuid()))
        guard let lookedUp = try parent.entry(parts.name) else { return ClientSocketSettings() }
        guard lookedUp.st_mode & S_IFMT == S_IFREG else {
            throw TrustedPath.failure("configuration is not a regular file", file.path, code: EINVAL)
        }
        let fd = openat(parent.descriptor, parts.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw TrustedPath.failure("openat configuration", file.path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw TrustedPath.failure("fstat configuration", file.path) }
        guard TrustedPath.same(lookedUp, info), info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == 0 || info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw TrustedPath.failure("untrusted configuration owner, mode or replacement", file.path, code: EPERM)
        }
        try TrustedPath.checkACL(fd, path: file.path)
        try afterOpen()
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw TrustedPath.failure("read configuration", file.path) }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return try JSONDecoder().decode(ClientSocketSettings.self, from: data)
    }
}
