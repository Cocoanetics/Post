import Foundation

/// How the one `post` binary tells its two roles apart, and how it recognises
/// a command line that runs the daemon.
///
/// - Started as `postd` (argv[0]'s last path component, as through the `postd -> post`
///   symlink), the binary is the daemon's own command, `PostDaemon`.
/// - Started under any other name it is the CLI, `PostCLI`, whose `daemon` group
///   offers the same commands as `post daemon …`.
enum DaemonCommandLine {
    /// The name that selects the daemon role: the former daemon executable's name,
    /// kept as a symlink so launchd plists and scripts that run `postd` keep working.
    static let aliasName = "postd"

    /// The names a daemon's executable can have. The kernel reports a process started
    /// through the `postd` symlink by its target, `post`; a pre-merge install runs a
    /// binary that is itself named `postd`.
    static let executableNames: Set<String> = ["post", aliasName]

    /// Whether a process started with `argv0` takes the daemon role.
    static func isDaemonAlias(argv0: String?) -> Bool {
        guard let argv0, !argv0.isEmpty else {
            return false
        }
        return URL(fileURLWithPath: argv0).lastPathComponent == aliasName
    }

    /// The arguments that make the executable at `executableURL` run the daemon in the
    /// foreground: `postd run` when it is reached under the alias name, else `post daemon run`.
    static func runArguments(forExecutable executableURL: URL) -> [String] {
        isDaemonAlias(argv0: executableURL.path) ? ["run"] : ["daemon", "run"]
    }

    /// Whether `argv` (argv[0] included) runs the daemon itself, as opposed to a command that
    /// controls it (`stop`, `status`, …), launches it in the background and exits
    /// (`postd start`), or does something else entirely (`post list`).
    ///
    /// These run the daemon:
    /// - `post daemon run`, `post daemon start --foreground`
    /// - `postd run`, `postd start --foreground`, `postd --foreground`
    static func runsDaemon(_ argv: [String]) -> Bool {
        guard let argv0 = argv.first else {
            return false
        }

        let arguments = argv.dropFirst()
        let positionals = arguments.filter { !$0.hasPrefix("-") }
        let foreground = arguments.contains("--foreground")

        var command = positionals[...]
        if !isDaemonAlias(argv0: argv0) {
            guard command.first == "daemon" else {
                return false
            }
            command = command.dropFirst()
        }

        switch command.first {
        case "run":
            return true
        case "start":
            return foreground
        case nil:
            // `postd` alone defaults to `start`; `post daemon` alone only prints help.
            return isDaemonAlias(argv0: argv0) && foreground
        default:
            return false
        }
    }
}
