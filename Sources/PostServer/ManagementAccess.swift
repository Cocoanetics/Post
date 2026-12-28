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
/// keys and admin keys, and store, delete and list IMAP/SMTP credentials.
///
/// Every management tool makes one check, `authorize(_:socketOnly:)`, which admits a call
/// in one of two ways:
///
/// - **Over the daemon's Unix socket**, where the kernel names the calling process's user
///   and group (`Session.peerCredentials`): the daemon's own user, root, and, if configured,
///   members of `adminGroup` (by the peer's effective group ID).
/// - **Over HTTPS with an admin key** (#82), only with `remoteAdmin` set. The request must come
///   from a TLS-terminating reverse proxy in `trustedProxies` that reports HTTPS for it
///   (`X-Forwarded-Proto: https`), and carry a valid admin key as its bearer token. Admin keys
///   themselves, and importing passwords from `~/.post.json`, stay socket-only.
///
/// Everything else is refused, whatever key it sends: TCP/Bonjour, stdio and in-process
/// callers, HTTP while `remoteAdmin` is off, and plain HTTP. An API key, scoped or not,
/// never grants management.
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
    /// Whether an admin key may manage over HTTPS; off unless `remoteAdmin` is set.
    public let remoteAdmin: Bool
    /// The TLS-terminating proxies whose `X-Forwarded-Proto` and `X-Forwarded-For` count.
    public let trustedProxies: [IPAddressRange]

    public init(
        ownerUID: UInt32 = UInt32(geteuid()), adminGroupID: UInt32? = nil,
        remoteAdmin: Bool = false, trustedProxies: [IPAddressRange] = []
    ) {
        self.ownerUID = ownerUID
        self.adminGroupID = adminGroupID
        self.remoteAdmin = remoteAdmin
        self.trustedProxies = trustedProxies
    }

    /// Whether `peer`, a caller over the socket, is the daemon's own user or root: the callers
    /// that can read the daemon's files themselves.
    ///
    /// Only for them does the daemon open a file by a path the caller gives, or fill in a
    /// password from `~/.post.json`. For anyone else, `adminGroup` included, it would hand out
    /// what the caller cannot read.
    public func isDaemonUser(_ peer: PeerCredentials) -> Bool {
        peer.uid == ownerUID || peer.uid == 0
    }

    /// Whether `peer`, a caller over the socket, may manage keys and credentials.
    public func allows(_ peer: PeerCredentials) -> Bool {
        if isDaemonUser(peer) {
            return true
        }
        if let adminGroupID, peer.gid == adminGroupID {
            return true
        }
        return false
    }

    /// Throws unless `peer` is a caller over the socket that `allows(_:)` admits.
    public func authorize(_ peer: PeerCredentials?) throws {
        _ = try authorize(peer.map(ManagementCaller.socket) ?? .other)
    }

    /// The check every management tool makes. Returns who was admitted, or throws why not.
    ///
    /// - Parameter socketOnly: The tool is never for a remote admin (admin keys, importing
    ///   passwords from `~/.post.json`).
    public func authorize(_ caller: ManagementCaller, socketOnly: Bool = false) throws -> ManagementGrant {
        switch caller {
        case .socket(let peer):
            guard allows(peer) else {
                throw ManagementAccessError.notPermitted(uid: peer.uid, gid: peer.gid)
            }
            return .socket(peer)
        case .other:
            throw ManagementAccessError.notOverSocket
        case .http(let request):
            guard remoteAdmin else {
                throw ManagementAccessError.remoteAdminOff
            }
            guard !socketOnly else {
                throw ManagementAccessError.socketOnly
            }
            guard request.peerAddress != nil else {
                throw ManagementAccessError.requestOriginUnknown
            }
            guard isHTTPS(request) else {
                throw ManagementAccessError.httpsRequired
            }
            guard let key = request.adminKey else {
                throw ManagementAccessError.adminKeyRequired
            }
            return .remote(adminKeyID: key.id, label: key.label, clientAddress: clientAddress(of: request))
        }
    }

    /// Whether `request` came over HTTPS: from a trusted proxy whose `X-Forwarded-Proto`
    /// names `https` for every hop it lists. A client that is not a trusted proxy may send
    /// the header too, so from anyone else it does not count.
    public func isHTTPS(_ request: RemoteManagementRequest) -> Bool {
        guard let peer = request.peerAddress, isTrustedProxy(peer), let proto = request.forwardedProto else {
            return false
        }
        let hops = proto.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return !hops.isEmpty && hops.allSatisfy { $0 == "https" }
    }

    /// The client's address for the audit log and the rate limit: behind a trusted proxy the
    /// last `X-Forwarded-For` entry, the one the proxy added; otherwise the peer's address.
    public func clientAddress(of request: RemoteManagementRequest) -> String? {
        if let peer = request.peerAddress, isTrustedProxy(peer),
           let last = request.forwardedFor?.split(separator: ",").last?.trimmingCharacters(in: .whitespaces),
           !last.isEmpty {
            return last
        }
        return request.peerAddress
    }

    /// Whether `address` is one of `trustedProxies`.
    public func isTrustedProxy(_ address: String) -> Bool {
        trustedProxies.contains { $0.contains(address) }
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

    /// The ranges of a `trustedProxies` setting; throws for an entry that is neither an IP
    /// address nor a CIDR range.
    public static func resolveTrustedProxies(_ entries: [String]) throws -> [IPAddressRange] {
        try entries.map { entry in
            guard let range = IPAddressRange(entry) else {
                throw ManagementAccessError.invalidTrustedProxy(entry)
            }
            return range
        }
    }
}

/// How a management call reached the daemon, as `ManagementAccessPolicy` judges it.
public enum ManagementCaller: Sendable, Equatable {
    /// Over the daemon's Unix socket, with the identity the kernel reported.
    case socket(PeerCredentials)
    /// Over HTTP.
    case http(RemoteManagementRequest)
    /// Over TCP/Bonjour or stdio, or in-process: nothing that can admit it.
    case other
}

/// What a management call over HTTP says about where it came from, and the admin key it
/// presented.
public struct RemoteManagementRequest: Sendable, Equatable {
    /// The address of the TCP peer: behind a reverse proxy, the proxy's. Nil while the
    /// transport does not report it.
    public var peerAddress: String?
    /// The request's `X-Forwarded-Proto`; counts only from a trusted proxy.
    public var forwardedProto: String?
    /// The request's `X-Forwarded-For`; counts only from a trusted proxy.
    public var forwardedFor: String?
    /// The admin key the bearer token is, if it is one.
    public var adminKey: AdminKeyInfo?
    /// Whether the request carried a bearer token at all.
    public var presentedToken: Bool

    public init(
        peerAddress: String? = nil, forwardedProto: String? = nil, forwardedFor: String? = nil,
        adminKey: AdminKeyInfo? = nil, presentedToken: Bool = false
    ) {
        self.peerAddress = peerAddress
        self.forwardedProto = forwardedProto
        self.forwardedFor = forwardedFor
        self.adminKey = adminKey
        self.presentedToken = presentedToken
    }
}

/// Who `ManagementAccessPolicy` admitted.
public enum ManagementGrant: Sendable, Equatable {
    /// A caller over the socket, by the identity the kernel reported.
    case socket(PeerCredentials)
    /// A remote admin over HTTPS: the admin key's ID and label, and the client's address.
    case remote(adminKeyID: String, label: String?, clientAddress: String?)

    /// Whether the caller is a remote admin, which gets no secret back and gives every
    /// password itself.
    public var isRemote: Bool {
        if case .remote = self {
            return true
        }
        return false
    }
}

public enum ManagementAccessError: Error, LocalizedError, Equatable, Sendable {
    /// The call came neither over the daemon's Unix socket nor over HTTP.
    case notOverSocket
    /// The caller over the socket is neither the daemon's user, nor root, nor in `adminGroup`.
    case notPermitted(uid: UInt32, gid: UInt32)
    /// `adminGroup` names no group on this system.
    case unknownGroup(String)
    /// A call over HTTP while `remoteAdmin` is off.
    case remoteAdminOff
    /// A tool that is only for callers over the socket, called over HTTP.
    case socketOnly
    /// The transport reports neither the peer nor the forwarded headers of the HTTP request,
    /// so HTTPS through a trusted proxy cannot be told from plain HTTP.
    case requestOriginUnknown
    /// A call over HTTP that did not come over HTTPS through a trusted proxy.
    case httpsRequired
    /// A call over HTTPS whose bearer token is not an admin key.
    case adminKeyRequired
    /// The client's address is locked out after failed admin key attempts.
    case tooManyFailedAttempts(retryAfterSeconds: Int)
    /// A `trustedProxies` entry that is neither an IP address nor a CIDR range.
    case invalidTrustedProxy(String)

    public var errorDescription: String? {
        switch self {
        case .notOverSocket:
            return """
                Managing API keys and credentials is only available to local callers over the daemon's socket \
                (`post api-key …` and `post credential …` on the daemon's machine), and with "remoteAdmin" to an \
                admin key over HTTPS; never over TCP or in-process, whatever API key is sent.
                """
        case .notPermitted(let uid, let gid):
            return """
                Managing API keys and credentials is only allowed for the daemon's own user, root, or members of \
                the configured "adminGroup"; the caller (uid \(uid), gid \(gid)) is none of them.
                """
        case .unknownGroup(let name):
            return "The \"adminGroup\" in ~/.post.json, \"\(name)\", is not a group on this system. Use a group name or a numeric group ID."
        case .remoteAdminOff:
            return """
                Managing API keys and credentials over HTTP is off. Set "remoteAdmin" in ~/.post.json on the \
                daemon's machine to allow it for an admin key over HTTPS, or use `post api-key …` and \
                `post credential …` there. An API key never grants it.
                """
        case .socketOnly:
            return """
                Admin keys and importing passwords from ~/.post.json are only available over the daemon's socket \
                (`post admin-key …` and `post credential import` on the daemon's machine), never over HTTP, \
                whatever key is sent.
                """
        case .requestOriginUnknown:
            return """
                The daemon cannot see this HTTP request's peer address and forwarded headers, so it cannot tell \
                HTTPS through a trusted proxy from plain HTTP; managing API keys and credentials over HTTP is refused.
                """
        case .httpsRequired:
            return """
                Managing API keys and credentials over HTTP needs HTTPS: the request must come through a \
                TLS-terminating reverse proxy listed in "trustedProxies" that sends "X-Forwarded-Proto: https". \
                Passwords and tokens are never accepted over plain HTTP.
                """
        case .adminKeyRequired:
            return """
                Managing API keys and credentials over HTTPS needs an admin key as the bearer token \
                (`post admin-key create` on the daemon's machine); an API key never grants it.
                """
        case .tooManyFailedAttempts(let seconds):
            return "Too many failed admin key attempts from this address. Try again in \(seconds) seconds."
        case .invalidTrustedProxy(let entry):
            return "The \"trustedProxies\" entry \"\(entry)\" in ~/.post.json is neither an IP address nor a CIDR range such as 10.0.0.0/8."
        }
    }
}
