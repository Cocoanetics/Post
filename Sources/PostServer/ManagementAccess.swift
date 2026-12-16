#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Foundation
import SwiftMCP

/// Who may call the daemon's management tools: the ones that create, list and delete API
/// keys and store, delete and list IMAP/SMTP credentials.
///
/// Only a caller over the daemon's Unix socket qualifies, because only there does the
/// kernel name the calling process's user and group (`Session.peerCredentials`). Of those,
/// the daemon's own user, root, and, if configured, members of `adminGroup` (by the peer's
/// effective group ID) are allowed. Callers over TCP/Bonjour, HTTP, stdio or in-process have
/// no peer credentials and are always refused, whatever API key they send: an API key never
/// grants management, and the management tools ignore it.
///
/// Trust model: scoped API keys restrict callers over TCP and HTTP (remote agents,
/// containers). A process running as the daemon's own OS user is trusted as that user, like
/// any other program the user runs. Scoped keys cannot contain a same-user process with
/// shell access, and the socket does not pretend to.
public struct ManagementAccessPolicy: Sendable, Equatable {
    /// The daemon's effective user ID.
    public let ownerUID: UInt32
    /// The group whose members are allowed too, if one is configured.
    public let adminGroupID: UInt32?

    public init(ownerUID: UInt32 = UInt32(geteuid()), adminGroupID: UInt32? = nil) {
        self.ownerUID = ownerUID
        self.adminGroupID = adminGroupID
    }

    /// Whether `peer`, a caller over the socket, may manage keys and credentials.
    public func allows(_ peer: PeerCredentials) -> Bool {
        if peer.uid == ownerUID || peer.uid == 0 {
            return true
        }
        if let adminGroupID, peer.gid == adminGroupID {
            return true
        }
        return false
    }

    /// Throws unless `peer` is a caller over the socket that `allows(_:)` admits.
    public func authorize(_ peer: PeerCredentials?) throws {
        guard let peer else {
            throw ManagementAccessError.notOverSocket
        }
        guard allows(peer) else {
            throw ManagementAccessError.notPermitted(uid: peer.uid, gid: peer.gid)
        }
    }

    /// The group ID for an `adminGroup` setting: a number is taken as a group ID, anything
    /// else is looked up as a group name.
    public static func resolveGroup(_ setting: String) throws -> UInt32 {
        let value = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ManagementAccessError.unknownGroup(setting)
        }
        if let number = UInt32(value) {
            return number
        }
        guard let entry = getgrnam(value) else {
            throw ManagementAccessError.unknownGroup(value)
        }
        return UInt32(entry.pointee.gr_gid)
    }
}

public enum ManagementAccessError: Error, LocalizedError, Equatable, Sendable {
    /// The call did not come over the daemon's Unix socket.
    case notOverSocket
    /// The caller over the socket is neither the daemon's user, nor root, nor in `adminGroup`.
    case notPermitted(uid: UInt32, gid: UInt32)
    /// `adminGroup` names no group on this system.
    case unknownGroup(String)

    public var errorDescription: String? {
        switch self {
        case .notOverSocket:
            return """
                Managing API keys and credentials is only available to local callers over the daemon's socket \
                (`post api-key …` and `post credential …` on the daemon's machine), never over TCP, HTTP or \
                in-process, whatever API key is sent.
                """
        case .notPermitted(let uid, let gid):
            return """
                Managing API keys and credentials is only allowed for the daemon's own user, root, or members of \
                the configured "adminGroup"; the caller (uid \(uid), gid \(gid)) is none of them.
                """
        case .unknownGroup(let name):
            return "The \"adminGroup\" in ~/.post.json, \"\(name)\", is not a group on this system. Use a group name or a numeric group ID."
        }
    }
}
