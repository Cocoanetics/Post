import XCTest
@testable import post

final class PostDaemonExecutablePathTests: XCTestCase {
    func testResolveExecutableURLFindsBareCommandOnPath() throws {
        let executableURL = try makeExecutable(named: "postd")

        let resolvedURL = try XCTUnwrap(
            ExecutablePathResolver.resolveExecutableURL(
                argv0: "postd",
                pathEnvironment: executableURL.deletingLastPathComponent().path,
                currentDirectoryPath: "/"
            )
        )

        XCTAssertEqual(resolvedURL.path, executableURL.standardizedFileURL.path)
    }

    func testCurrentExecutableURLPrefersAbsoluteBundleExecutableURL() throws {
        let executableURL = try makeExecutable(named: "postd")

        let resolvedURL = try ExecutablePathResolver.currentExecutableURL(
            bundleExecutableURL: executableURL,
            argv0: "postd",
            environment: [:],
            currentDirectoryPath: "/"
        )

        XCTAssertEqual(resolvedURL.path, executableURL.standardizedFileURL.path)
    }

    private func makeExecutable(named name: String) throws -> URL {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let executableDirectoryURL = directoryURL.appendingPathComponent("bin", isDirectory: true)
        let executableURL = executableDirectoryURL.appendingPathComponent(name)

        try fileManager.createDirectory(at: executableDirectoryURL, withIntermediateDirectories: true)
        XCTAssertTrue(fileManager.createFile(atPath: executableURL.path, contents: Data("#!/bin/sh\n".utf8)))
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)

        addTeardownBlock {
            try? fileManager.removeItem(at: directoryURL)
        }

        return executableURL
    }
}

final class DaemonCommandLineTests: XCTestCase {
    func testPostdAliasSelectsDaemonRole() {
        XCTAssertTrue(DaemonCommandLine.isDaemonAlias(argv0: "postd"))
        XCTAssertTrue(DaemonCommandLine.isDaemonAlias(argv0: "/opt/homebrew/bin/postd"))
        XCTAssertTrue(DaemonCommandLine.isDaemonAlias(argv0: "./postd"))
    }

    func testOtherNamesSelectCLIRole() {
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: "post"))
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: "/opt/homebrew/bin/post"))
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: "/usr/local/bin/postd-old"))
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: "/tmp/postd/post"))
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: ""))
        XCTAssertFalse(DaemonCommandLine.isDaemonAlias(argv0: nil))
    }

    func testRelaunchArgumentsMatchExecutableName() {
        XCTAssertEqual(
            DaemonCommandLine.runArguments(forExecutable: URL(fileURLWithPath: "/opt/homebrew/bin/post")),
            ["daemon", "run"]
        )
        XCTAssertEqual(
            DaemonCommandLine.runArguments(forExecutable: URL(fileURLWithPath: "/opt/homebrew/bin/postd")),
            ["run"]
        )
    }

    func testRelaunchArgumentsRunTheDaemon() {
        for path in ["/opt/homebrew/bin/post", "/opt/homebrew/bin/postd"] {
            let url = URL(fileURLWithPath: path)
            XCTAssertTrue(DaemonCommandLine.runsDaemon([path] + DaemonCommandLine.runArguments(forExecutable: url)), path)
        }
    }

    func testCommandLinesThatRunTheDaemon() {
        let daemonCommandLines: [[String]] = [
            ["post", "daemon", "run"],
            ["/opt/homebrew/bin/post", "daemon", "start", "--foreground"],
            ["post", "daemon", "--foreground", "start"],
            ["postd", "run"],
            ["/opt/homebrew/bin/postd", "start", "--foreground"],
            ["postd", "--foreground"]
        ]

        for argv in daemonCommandLines {
            XCTAssertTrue(DaemonCommandLine.runsDaemon(argv), argv.joined(separator: " "))
        }
    }

    func testCommandLinesThatDoNotRunTheDaemon() {
        let otherCommandLines: [[String]] = [
            [],
            ["post"],
            ["post", "list", "--server", "work"],
            ["post", "status"],
            ["post", "run"],
            ["post", "daemon"],
            ["post", "daemon", "start"],
            ["post", "daemon", "status"],
            ["post", "daemon", "stop"],
            ["post", "daemon", "reload"],
            ["post", "daemon", "--foreground"],
            ["post", "search", "daemon", "run"],
            ["postd"],
            ["postd", "start"],
            ["postd", "status"],
            ["postd", "stop", "--foreground"],
            ["postd", "daemon", "run"]
        ]

        for argv in otherCommandLines {
            XCTAssertFalse(DaemonCommandLine.runsDaemon(argv), argv.joined(separator: " "))
        }
    }
}

final class PIDFileManagerIdentityTests: XCTestCase {
    func testIsDaemonProcessReturnsFalseForNonExistentPID() {
        // A PID vanishingly unlikely to be in use.
        XCTAssertFalse(PIDFileManager.isDaemonProcess(Int32.max - 1))
    }

    func testIsDaemonProcessReturnsFalseForRunningProcessThatIsNotPost() {
        // The test runner's own PID exists, but its executable isn't named "post" or "postd" —
        // this is the stale-PID-after-reboot scenario from the bug report.
        XCTAssertFalse(PIDFileManager.isDaemonProcess(getpid()))
    }

    func testArgumentsForPIDReadsCommandLine() throws {
        let process = try launchShell(named: "post", arguments: ["one", "two words"])
        let arguments = try XCTUnwrap(PIDFileManager.arguments(forPID: process.processIdentifier))
        XCTAssertEqual(Array(arguments.dropFirst()), ["-s", "one", "two words"])
        XCTAssertEqual(URL(fileURLWithPath: try XCTUnwrap(arguments.first)).lastPathComponent, "post")
    }

    func testIsDaemonProcessReturnsTrueForPostDaemonRun() throws {
        let process = try launchShell(named: "post", arguments: ["daemon", "run"])
        XCTAssertTrue(PIDFileManager.isDaemonProcess(process.processIdentifier))
    }

    func testIsDaemonProcessReturnsTrueForPostdStartForeground() throws {
        let process = try launchShell(named: "postd", arguments: ["start", "--foreground"])
        XCTAssertTrue(PIDFileManager.isDaemonProcess(process.processIdentifier))
    }

    func testIsDaemonProcessReturnsFalseForPostCLICommand() throws {
        // A CLI invocation that reused the daemon's stale PID must not be signalled.
        let process = try launchShell(named: "post", arguments: ["list", "--server", "work"])
        XCTAssertFalse(PIDFileManager.isDaemonProcess(process.processIdentifier))
    }

    func testIsDaemonProcessReturnsFalseForPostDaemonStatus() throws {
        let process = try launchShell(named: "post", arguments: ["daemon", "status"])
        XCTAssertFalse(PIDFileManager.isDaemonProcess(process.processIdentifier))
    }

    func testIsDaemonProcessReturnsFalseForOtherExecutableWithDaemonArguments() throws {
        let process = try launchShell(named: "mail", arguments: ["daemon", "run"])
        XCTAssertFalse(PIDFileManager.isDaemonProcess(process.processIdentifier))
    }

    /// Starts a copy of `bash` named `name` as `name -s <arguments>`: with `-s` it reads its
    /// commands from standard input, which stays open, so it waits there with `arguments` as
    /// its positional parameters. The process's own executable path (as `proc_pidpath` or
    /// `/proc/<pid>/exe` reports it) then ends in `name`, and its command line carries
    /// `arguments`, which a `#!/bin/sh` script named `name` wouldn't give: the kernel execs
    /// the interpreter, not the script.
    private func launchShell(named name: String, arguments: [String]) throws -> Process {
        let binaryURL = try makeExecutableCopy(of: "/bin/bash", named: name)

        let process = Process()
        let input = Pipe()
        process.executableURL = binaryURL
        process.arguments = ["-s"] + arguments
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()

        addTeardownBlock {
            process.terminate()
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }

        return process
    }

    /// Copies the binary at `path` to a file named `name` in a fresh temporary directory.
    private func makeExecutableCopy(of path: String, named name: String) throws -> URL {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let binaryURL = directoryURL.appendingPathComponent(name)

        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try fileManager.copyItem(at: URL(fileURLWithPath: path), to: binaryURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryURL.path)

        addTeardownBlock {
            try? fileManager.removeItem(at: directoryURL)
        }

        return binaryURL
    }

    func testStrippingDeletedSuffixRemovesKernelAnnotation() {
        XCTAssertEqual(
            PIDFileManager.strippingDeletedSuffix(from: "/usr/local/bin/postd (deleted)"),
            "/usr/local/bin/postd"
        )
    }

    func testStrippingDeletedSuffixLeavesOrdinaryPathUnchanged() {
        XCTAssertEqual(
            PIDFileManager.strippingDeletedSuffix(from: "/usr/local/bin/postd"),
            "/usr/local/bin/postd"
        )
    }
}

/// The daemon must not log what travels over its transports: passwords, tokens, API keys.
final class DaemonLogLevelTests: XCTestCase {
    func testSwiftMCPTransportsDoNotTraceMessages() {
        for label in [
            "com.cocoanetics.SwiftMCP.UnixSocketTransport",
            "com.cocoanetics.SwiftMCP.TCPBonjourTransport",
            "com.cocoanetics.SwiftMCP.HTTPSSETransport",
            "com.cocoanetics.SwiftMCP.StdioTransport",
        ] {
            XCTAssertEqual(DaemonLogLevel.level(forLabel: label), .debug, label)
        }
        XCTAssertEqual(DaemonLogLevel.level(forLabel: "com.cocoanetics.Post.PostServer"), .trace)
    }
}
