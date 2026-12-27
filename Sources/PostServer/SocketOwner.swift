#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation

/// An optional client trust pin; it never grants daemon management permission.
public struct SocketOwner: Codable, Equatable, Sendable {
    public let value: String

    public init(_ value: String) throws {
        self.value = value
        _ = try uid()
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) {
            value = text
        } else if let number = try? container.decode(UInt32.self) {
            value = String(number)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "socketOwner must be a user name or a non-negative UID integer.")
        }
        _ = try uid()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public func uid() throws -> UInt32 {
        func invalid() -> DaemonSocketError {
            .cannotInspect(path: "socketOwner", reason: "Invalid or unknown user '\(value)'; require a user name or UID from 0 through 4294967294.")
        }
        guard !value.isEmpty, value == value.trimmingCharacters(in: .whitespacesAndNewlines), !value.utf8.contains(0) else { throw invalid() }
        if value.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) {
            guard let number = UInt32(value), number != UInt32.max else { throw invalid() }
            return number
        }
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var size = 1024
        while size <= 1_048_576 {
            var buffer = [CChar](repeating: 0, count: size)
            let code = getpwnam_r(value, &entry, &buffer, buffer.count, &result)
            if code == ERANGE { size *= 2; continue }
            guard code == 0, result != nil, entry.pw_uid != UInt32.max else { throw invalid() }
            return UInt32(entry.pw_uid)
        }
        throw invalid()
    }
}

public struct ClientSocketSettings: Decodable, Equatable, Sendable {
    public let socketPath: String?
    public let socketOwner: SocketOwner?

    public init(socketPath: String? = nil, socketOwner: SocketOwner? = nil) {
        self.socketPath = socketPath
        self.socketOwner = socketOwner
    }
}
