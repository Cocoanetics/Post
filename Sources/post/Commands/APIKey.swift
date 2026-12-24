import ArgumentParser
import Foundation
import PostServer

extension PostCLI {
    struct APIKey: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "api-key",
            abstract: "Manage scoped API keys for MCP access (through the running daemon)",
            discussion: """
                The daemon keeps the keys; these commands ask it over its local socket, so the daemon \
                must be running. A new key works and a deleted key stops working on the next request.
                """,
            subcommands: [Create.self, List.self, Delete.self]
        )

        struct Create: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Create an API key scoped to selected servers and protocols")

            @Option(name: .long, help: "Allowed server IDs (comma-separated)")
            var servers: String

            @Option(name: .long, help: "Allowed scopes: imap, smtp (comma-separated). Default: imap")
            var scopes: String?

            func run() async throws {
                let serverIDs = servers
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                guard !serverIDs.isEmpty else {
                    throw ValidationError("At least one server ID is required.")
                }

                let scopeList: [String]?
                if let scopesStr = scopes {
                    let list = scopesStr
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                        .filter { !$0.isEmpty }
                    guard !list.isEmpty, list.allSatisfy({ $0 == "imap" || $0 == "smtp" }) else {
                        throw ValidationError("Invalid scopes. Use 'imap', 'smtp', or both.")
                    }
                    scopeList = list
                } else {
                    scopeList = nil  // The daemon defaults to ["imap"]
                }

                let key = try await PostProxy.withManagementClient { client in
                    try await client.createAPIKey(servers: serverIDs, scopes: scopeList)
                }
                print("API key: \(key.token ?? "-")")
                print("ID: \(key.id)")
                print("Allowed servers: \(key.servers.joined(separator: ", "))")
                print("Scopes: \(key.scopes.joined(separator: ", "))")
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List stored API keys")

            func run() async throws {
                let keys = try await PostProxy.withManagementClient { client in
                    try await client.listAPIKeys()
                }

                if keys.isEmpty {
                    print("No API keys stored.")
                    return
                }

                for key in keys {
                    let servers = key.servers.joined(separator: ", ")
                    let scopes = key.scopes.joined(separator: ", ")
                    print("\(key.token ?? key.id)  \(key.id)  \(key.createdAt)  servers:[\(servers)]  scopes:[\(scopes)]")
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete a stored API key, by its token or its ID")

            @Option(name: .long, help: "API key token (UUID)")
            var token: String?

            @Option(name: .long, help: "API key ID (key-…), as `post api-key list` shows it")
            var id: String?

            func validate() throws {
                guard (token == nil) != (id == nil) else {
                    throw ValidationError("Give either --token or --id.")
                }
            }

            func run() async throws {
                let message = try await PostProxy.withManagementClient { client in
                    try await client.deleteAPIKey(token: token, id: id)
                }
                print(message)
            }
        }
    }
}
