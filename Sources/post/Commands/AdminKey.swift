import ArgumentParser
import Foundation
import PostServer

extension PostCLI {
    struct AdminKey: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "admin-key",
            abstract: "Manage admin keys for remote admin over HTTPS (through the running daemon)",
            discussion: """
                An admin key lets a client on another machine manage API keys and credentials over HTTPS, \
                when "remoteAdmin" is set in ~/.post.json; API keys never can. Admin keys are made, listed \
                and deleted only over the daemon's local socket, on its machine. The daemon keeps only a \
                hash of each key, so a new key is shown once.
                """,
            subcommands: [Create.self, List.self, Delete.self]
        )

        struct Create: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Create an admin key; it is shown only now")

            @Option(name: .long, help: "What the key is for, e.g. the machine it is used from")
            var label: String?

            func run() async throws {
                let key = try await PostProxy.withManagementClient { client in
                    try await client.createAdminKey(label: label)
                }
                print("Admin key: \(key.key)")
                print("ID: \(key.id)")
                if let label = key.label {
                    print("Label: \(label)")
                }
                print("Store it now: the daemon keeps only its hash and cannot show it again.")
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List admin keys (without the keys)")

            func run() async throws {
                let keys = try await PostProxy.withManagementClient { client in
                    try await client.listAdminKeys()
                }

                if keys.isEmpty {
                    print("No admin keys stored.")
                    return
                }

                for key in keys {
                    print("\(key.id)  \(key.createdAt)\(key.label.map { "  \($0)" } ?? "")")
                }
            }
        }

        struct Delete: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Delete an admin key")

            @Option(name: .long, help: "Admin key ID (admin-…), as `post admin-key list` shows it")
            var id: String

            func run() async throws {
                let message = try await PostProxy.withManagementClient { client in
                    try await client.deleteAdminKey(id: id)
                }
                print(message)
            }
        }
    }
}
