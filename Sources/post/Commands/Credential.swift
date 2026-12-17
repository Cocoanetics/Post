import ArgumentParser
import Foundation
import PostServer

extension ConnectionSecurity: ExpressibleByArgument {}

extension CredentialProtocol: ExpressibleByArgument {}

extension PostCLI {
    struct Credential: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage IMAP and SMTP credentials in the daemon's secret store (the Keychain on macOS)",
            discussion: """
                Only the daemon reads and writes the secret store; these commands ask it over its local \
                socket, so the daemon must be running. A changed login is used from the next connection on.
                """,
            subcommands: [Set.self, AddOAuth.self, Delete.self, List.self, Import.self]
        )

        struct Set: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "set",
                abstract: "Store IMAP or SMTP credentials in the daemon's secret store",
                discussion: """
                    --protocol selects which login this is (default imap). For smtp the default port is 465. \
                    Missing values fall back to the server's smtp.credentials in ~/.post.json, then to its \
                    stored IMAP host and username; the daemon works them out. --security tls|starttls is \
                    stored with the credential; when omitted, the mode follows the port (IMAP 993 / SMTP 465 \
                    use TLS, otherwise STARTTLS). Needs the running daemon.
                    """
            )

            @Option(name: .long, help: "Server identifier")
            var server: String

            @Option(name: .customLong("protocol"), help: "Which login this is: imap or smtp [default: imap]")
            var credentialProtocol: CredentialProtocol = .imap

            @Option(name: .long, help: "Connection mode: tls or starttls [default: from the port]")
            var security: ConnectionSecurity?

            @Option(name: .long, help: "IMAP or SMTP host")
            var host: String?

            @Option(name: .long, help: "IMAP or SMTP port [default: 993 for imap, 465 for smtp]")
            var port: Int?

            @Option(name: .long, help: "IMAP or SMTP username")
            var username: String?

            @Option(name: .long, help: "IMAP or SMTP password")
            var password: String?

            func run() async throws {
                let stored = try await PostProxy.withManagementClient { client in
                    // Ask only for what the daemon does not know already.
                    let known = try await client.credentialDefaults(server: server, credentialProtocol: credentialProtocol)
                    let resolvedHost = try host.resolvedRequiredValue(fallback: known.host, prompt: "Host")
                    let resolvedPort = try port.resolvedPort(
                        fallback: known.port, prompt: "Port", defaultValue: known.defaultPort)
                    let resolvedUsername = try username.resolvedRequiredValue(fallback: known.username, prompt: "Username")

                    // nil lets the daemon use the password from ~/.post.json.
                    var resolvedPassword: String?
                    if let explicitPassword = password?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitPassword.isEmpty {
                        resolvedPassword = explicitPassword
                    } else if !known.hasPassword {
                        print("Password: ", terminator: "")
                        let entered = String.readPassword()
                        guard !entered.isEmpty else {
                            print("Password cannot be empty.")
                            throw ExitCode.failure
                        }
                        resolvedPassword = entered
                    }

                    return try await client.setCredential(
                        server: server,
                        credentialProtocol: credentialProtocol,
                        host: resolvedHost,
                        port: resolvedPort,
                        username: resolvedUsername,
                        password: resolvedPassword,
                        security: security?.rawValue
                    )
                }
                print("\(credentialProtocol.label) credential stored for server '\(stored.server)' in \(stored.store).")
            }
        }

        struct AddOAuth: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "add-oauth",
                abstract: "Authorize an account with OAuth 2.0 (XOAUTH2) and store the tokens in the secret store",
                discussion: """
                    Without --refresh-token or --access-token, opens the provider's consent page in \
                    your browser and receives the result on a short-lived 127.0.0.1 listener (PKCE S256). \
                    You bring your own OAuth client ID: create a "Desktop app" client in the Google Cloud \
                    console. With --refresh-token (and/or --access-token) the tokens are imported as given.
                    """
            )

            @Option(name: .long, help: "Server identifier")
            var server: String

            @Option(name: .long, help: "Full mailbox address, used as the XOAUTH2 user")
            var email: String

            @Option(name: .long, help: "OAuth client ID (Google Cloud 'Desktop app' client)")
            var clientId: String?

            @Option(name: .long, help: "OAuth client secret, if the provider requires one")
            var clientSecret: String?

            @Option(name: .long, help: "IMAP host [default: imap.gmail.com]")
            var host: String?

            @Option(name: .long, help: "IMAP port [default: 993]")
            var port: Int?

            @Option(name: .long, help: "SMTP host used for sending with this token [default: smtp.gmail.com]")
            var smtpHost: String?

            @Option(name: .long, help: "SMTP port [default: 465]")
            var smtpPort: Int?

            @Option(name: .long, help: "OAuth scope [default: https://mail.google.com/]")
            var scope: String?

            @Option(name: .long, help: "Authorization endpoint [default: Google]")
            var authorizationEndpoint: String?

            @Option(name: .long, help: "Token endpoint [default: Google]")
            var tokenEndpoint: String?

            @Option(name: .long, help: "Import an existing refresh token instead of opening the browser")
            var refreshToken: String?

            @Option(name: .long, help: "Import an existing access token (expires within the hour; give --refresh-token too)")
            var accessToken: String?

            @Option(name: .long, help: "Seconds to wait for the browser authorization")
            var timeout: Int = 300

            @Flag(name: .long, help: "Print the authorization URL instead of opening the browser")
            var noBrowser = false

            func run() async throws {
                let google = OAuthProvider.google
                func endpoint(_ value: String?, default fallback: URL) throws -> URL {
                    guard let value else { return fallback }
                    guard let url = URL(string: value), url.scheme == "https" else {
                        throw ValidationError("'\(value)' is not an https URL.")
                    }
                    return url
                }
                let provider = OAuthProvider(
                    authorizationEndpoint: try endpoint(authorizationEndpoint, default: google.authorizationEndpoint),
                    tokenEndpoint: try endpoint(tokenEndpoint, default: google.tokenEndpoint),
                    scope: scope ?? google.scope,
                    imapHost: host ?? google.imapHost,
                    imapPort: port ?? google.imapPort,
                    smtpHost: smtpHost ?? google.smtpHost,
                    smtpPort: smtpPort ?? google.smtpPort
                )

                // Only the daemon stores secrets: make sure it is there, and lets us manage
                // credentials, before the browser opens. The authorization can take minutes, so
                // the result is sent over a fresh connection afterwards.
                _ = try await PostProxy.withManagementClient { client in
                    try await client.listCredentials(credentialProtocol: .imap)
                }

                let resolvedClientID = try clientId.resolvedRequiredValue(fallback: nil, prompt: "OAuth client ID")
                let secret = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines)
                let credentials: OAuthCredentials

                let importedRefresh = refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                let importedAccess = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines)
                if (importedRefresh?.isEmpty == false) || (importedAccess?.isEmpty == false) {
                    credentials = OAuthCredentials(
                        email: email,
                        clientID: resolvedClientID,
                        clientSecret: secret?.isEmpty == false ? secret : nil,
                        accessToken: importedAccess?.isEmpty == false ? importedAccess : nil,
                        refreshToken: importedRefresh?.isEmpty == false ? importedRefresh : nil,
                        expiresAt: nil,
                        tokenEndpoint: provider.tokenEndpoint,
                        smtpHost: provider.smtpHost,
                        smtpPort: provider.smtpPort
                    )
                } else {
                    #if canImport(CryptoKit) && canImport(Network)
                    let request = OAuthAuthorizationFlow.Request(
                        email: email,
                        clientID: resolvedClientID,
                        clientSecret: secret?.isEmpty == false ? secret : nil,
                        provider: provider,
                        smtpHost: provider.smtpHost,
                        smtpPort: provider.smtpPort,
                        timeout: TimeInterval(timeout)
                    )
                    let openBrowser = !noBrowser
                    credentials = try await OAuthAuthorizationFlow.authorize(request) { url in
                        print("Authorize Post in your browser:\n\n  \(url.absoluteString)\n")
                        if openBrowser {
                            let open = Process()
                            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                            open.arguments = [url.absoluteString]
                            try? open.run()
                        }
                        print("Waiting for the authorization to finish…")
                    }
                    #else
                    throw ValidationError(
                        "Authorizing in the browser is not available on this platform. Authorize on a Mac, or pass --refresh-token from an existing authorization.")
                    #endif
                }

                let stored = try await PostProxy.withManagementClient { client in
                    try await client.storeOAuthCredential(
                    server: server,
                    host: provider.imapHost,
                    port: provider.imapPort,
                    email: credentials.email,
                    clientID: credentials.clientID,
                    clientSecret: credentials.clientSecret,
                    accessToken: credentials.accessToken,
                    refreshToken: credentials.refreshToken,
                    expiresAt: credentials.expiresAt,
                    tokenEndpoint: credentials.tokenEndpoint,
                    smtpHost: credentials.smtpHost,
                    smtpPort: credentials.smtpPort
                    )
                }
                print("OAuth credential stored for server '\(stored.server)' in \(stored.store).")
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "delete",
                abstract: "Remove IMAP or SMTP credentials from the secret store"
            )

            @Option(name: .long, help: "Server identifier")
            var server: String

            @Option(name: .customLong("protocol"), help: "Which login to remove: imap or smtp [default: imap]")
            var credentialProtocol: CredentialProtocol = .imap

            func run() async throws {
                let message = try await PostProxy.withManagementClient { client in
                    try await client.deleteCredential(server: server, credentialProtocol: credentialProtocol)
                }
                print(message)
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "list",
                abstract: "List stored IMAP and SMTP credentials"
            )

            @Option(name: .customLong("protocol"), help: "Only list this kind: imap or smtp [default: both]")
            var credentialProtocol: CredentialProtocol?

            func run() async throws {
                let credentials = try await PostProxy.withManagementClient { client in
                    try await client.listCredentials(credentialProtocol: credentialProtocol)
                }

                if credentials.isEmpty {
                    print("No credentials stored.")
                    return
                }
                let fromFile = credentials.filter { $0.fromConfigFile == true }

                func protocolName(_ credential: CredentialInfo) -> String {
                    credential.credentialProtocol
                }
                func securityName(_ credential: CredentialInfo) -> String {
                    credential.isOAuth ? "oauth" : (credential.security ?? "auto")
                }

                let idWidth = max("ID".count, credentials.map { $0.server.count }.max() ?? 0)
                let protocolWidth = max("Protocol".count, credentials.map { protocolName($0).count }.max() ?? 0)
                let userWidth = max("Username".count, credentials.map { $0.username.count }.max() ?? 0)
                let securityWidth = max("Security".count, credentials.map { securityName($0).count }.max() ?? 0)
                func source(_ credential: CredentialInfo) -> String {
                    credential.fromConfigFile == true ? "config file" : "secret store"
                }
                let hostWidth = max("Host".count, credentials.map { "\($0.host):\($0.port)".count }.max() ?? 0)

                print("\("ID".padded(to: idWidth))  \("Protocol".padded(to: protocolWidth))  \("Username".padded(to: userWidth))  \("Security".padded(to: securityWidth))  \("Host".padded(to: hostWidth))  Source")
                print([idWidth, protocolWidth, userWidth, securityWidth, hostWidth, 6].map { String(repeating: "-", count: $0) }.joined(separator: "  "))

                for cred in credentials {
                    print("\(cred.server.padded(to: idWidth))  \(protocolName(cred).padded(to: protocolWidth))  \(cred.username.padded(to: userWidth))  \(securityName(cred).padded(to: securityWidth))  \("\(cred.host):\(cred.port)".padded(to: hostWidth))  \(source(cred))")
                }

                ConfigPasswordHint.print(servers: fromFile.map(\.server), file: fromFile.first?.store ?? "~/.post.json")
            }
        }

        struct Import: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "import",
                abstract: "Move the plain-text passwords of ~/.post.json into the daemon's secret store",
                discussion: """
                    The daemon copies each IMAP and SMTP login that has a password in ~/.post.json into its \
                    secret store and reads it back. Only then does it remove the "password" fields from the \
                    file, after saving the previous file as ~/.post.json.bak (which still holds the \
                    passwords: delete it once you have checked the result). Other settings and unknown keys \
                    are kept; a symlinked file is written through to its target, with its permissions kept. \
                    If the store already has the same login, the password is only removed from the file. If \
                    the store has a different host or username, that server is reported and left untouched. \
                    With --keep-config the logins are copied but the file is not changed, for a file synced \
                    between machines: run that on each machine, then a plain import once. The CLI never reads \
                    the passwords itself. Needs the running daemon.
                    """
            )

            @Option(name: .long, help: "Only this server [default: every server with a password in ~/.post.json]")
            var server: String?

            @Flag(name: .long, help: "Copy into the secret store but leave ~/.post.json unchanged")
            var keepConfig = false

            func run() async throws {
                let report = try await PostProxy.withManagementClient { client in
                    try await client.importCredentials(server: server, keepConfig: keepConfig)
                }

                if report.servers.isEmpty {
                    print("No passwords in \(report.configFile); nothing to import.")
                    return
                }
                for entry in report.servers {
                    print(entry.summary)
                }
                if let backup = report.backupFile {
                    print("The previous \(report.configFile) is in \(backup); it still holds the passwords, so delete it once you have checked the result.")
                }
                if let error = report.configError {
                    "Could not rewrite \(report.configFile): \(error)\n".writeToStandardError()
                }
                if report.configError != nil || report.servers.contains(where: { $0.outcome == "conflict" || $0.outcome == "failed" }) {
                    throw ExitCode.failure
                }
            }
        }

    }
}
