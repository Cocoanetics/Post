/// The binary's entry point: one executable is both the CLI and the daemon.
///
/// Started as `postd` — the symlink that keeps launchd plists and scripts working — it is
/// the daemon's own command (`postd start|stop|reload|status|run`, bare `postd` starts it).
/// Under any other name it is the CLI, which reaches the same commands as `post daemon …`.
@main
enum PostEntryPoint {
    static func main() async {
        if DaemonCommandLine.isDaemonAlias(argv0: CommandLine.arguments.first) {
            await PostDaemon.main()
        } else {
            await PostCLI.main()
        }
    }
}
