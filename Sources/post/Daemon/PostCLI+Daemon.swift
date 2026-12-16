import ArgumentParser

extension PostCLI {
    /// `post daemon start|stop|reload|status|run`: the commands the binary also offers
    /// when started as `postd`.
    struct Daemon: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "daemon",
            abstract: "Start, stop, reload or check the Post daemon (also available as `postd`)",
            subcommands: PostDaemon.subcommands
        )
    }
}
