import Foundation

/// Which login of a server a stored credential is: the IMAP login or the SMTP login.
public enum CredentialProtocol: String, Codable, Sendable, CaseIterable {
    case imap
    case smtp

    public var defaultPort: Int {
        switch self {
        case .imap: return 993
        case .smtp: return 465
        }
    }

    public var label: String { rawValue.uppercased() }

    public var credentialType: CredentialStore.CredentialType {
        switch self {
        case .imap: return .imap
        case .smtp: return .smtp
        }
    }

    /// The values to use for whatever a new login leaves out.
    public struct Fallback: Sendable, Equatable {
        public var host: String?
        public var port: Int?
        public var username: String?
        public var password: String?
        public var security: ConnectionSecurity?

        public init(host: String? = nil, port: Int? = nil, username: String? = nil, password: String? = nil, security: ConnectionSecurity? = nil) {
            self.host = host
            self.port = port
            self.username = username
            self.password = password
            self.security = security
        }
    }

    /// Host, port, username and password already known for a server. IMAP takes the
    /// server's inline `credentials`. SMTP prefers its `smtp.credentials`, then the stored
    /// IMAP login's host and username, then the inline IMAP host and username; an IMAP
    /// port is never used for SMTP.
    public static func fallbackCredentials(
        for credentialProtocol: CredentialProtocol,
        server: PostConfiguration.ServerConfiguration?,
        storedIMAP: (host: String, username: String)? = nil
    ) -> Fallback {
        let imap = server?.credentials
        switch credentialProtocol {
        case .imap:
            return Fallback(host: imap?.host, port: imap?.port, username: imap?.username, password: imap?.password, security: imap?.security)
        case .smtp:
            let smtp = server?.smtp?.credentials
            return Fallback(
                host: smtp?.host ?? storedIMAP?.host ?? imap?.host,
                port: smtp?.port,
                username: smtp?.username ?? storedIMAP?.username ?? imap?.username,
                password: smtp?.password,
                security: smtp?.security)
        }
    }
}
