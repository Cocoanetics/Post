import Foundation

/// The note the CLI prints to stderr, once per command, while the daemon reports plain-text
/// passwords in ~/.post.json (#73). Those passwords keep working; the note points to the import.
enum ConfigPasswordHint {
    static func message(servers: [String], file: String = "~/.post.json") -> String? {
        let ids = Array(Set(servers)).sorted()
        guard !ids.isEmpty else { return nil }
        let noun = ids.count == 1 ? "server" : "servers"
        let list = ids.map { "'\($0)'" }.joined(separator: ", ")
        return """
            Note: \(file) still holds plain-text passwords for \(noun) \(list). They keep working; \
            move them into the daemon's secret store with `post credential import`.

            """
    }

    static func print(servers: [String], file: String = "~/.post.json") {
        message(servers: servers, file: file)?.writeToStandardError()
    }
}
