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

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import PostServer
import SwiftMCP

final class PostDaemonSocketStartupTests: XCTestCase {
    private func fixture() throws -> String {
        var template = Array("/tmp/poststart.XXXXXX".utf8CString)
        guard let pointer = mkdtemp(&template) else { throw POSIXError(.EIO) }
        let root = URL(fileURLWithPath: String(cString: pointer)).resolvingSymlinksInPath().path
        XCTAssertEqual(chmod(root, 0o755), 0)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: root) }
        return root
    }

    private func start(_ path: String, group: UInt32? = nil, pin: SocketOwner? = nil) async throws -> UnixSocketTransport {
        let configuration = PostConfiguration(servers: [:], httpPort: nil, socketPath: path, socketOwner: pin)
        let server = PostServer(configuration: configuration, secretStore: InMemorySecretStore())
        let transport = try await PostDaemon.Start.startSocket(server: server, configuration: configuration, adminGroupID: group)
        addTeardownBlock { try? await transport.stop() }
        return transport
    }

    func testProductionSocketStartupPermissions() async throws {
        let root = try fixture()
        for group in [nil, UInt32(getegid())] as [UInt32?] {
            let path = root + (group == nil ? "/owner/nested/s" : "/group/nested/s")
            let transport = try await start(path, group: group)
            var info = stat()
            XCTAssertEqual(lstat(transport.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, group == nil ? 0o600 : 0o660)
            XCTAssertEqual(info.st_uid, geteuid())
            if let group { XCTAssertEqual(info.st_gid, group) }
            var directory = stat()
            XCTAssertEqual(lstat(URL(fileURLWithPath: path).deletingLastPathComponent().path, &directory), 0)
            XCTAssertEqual(directory.st_mode & 0o7777, group == nil ? 0o700 : 0o750)
        }
    }

    func testProductionStartupRejectsUnsafeExistingPaths() async throws {
        let root = try fixture()
        let path = root + "/s"
        XCTAssertTrue(FileManager.default.createFile(atPath: path, contents: Data()))
        do { _ = try await start(path); XCTFail("regular endpoint") } catch { XCTAssertTrue(error is DaemonSocketError) }
        XCTAssertEqual(unlink(path), 0)
        XCTAssertEqual(symlink("/dev/null", path), 0)
        do { _ = try await start(path); XCTFail("symlink endpoint") } catch { XCTAssertTrue(error is DaemonSocketError) }
        XCTAssertEqual(unlink(path), 0)
        XCTAssertEqual(chmod(root, 0o777), 0)
        do { _ = try await start(path); XCTFail("unsafe directory") } catch { XCTAssertTrue(error is DaemonSocketError) }
        XCTAssertEqual(chmod(root, 0o700), 0)
        do { _ = try await start(path, group: UInt32(getegid())); XCTFail("inaccessible group directory") }
        catch { XCTAssertTrue(error.localizedDescription.contains("traverse"), "\(error)") }
    }

    func testProductionStartupPropagatesPermissionFailures() async throws {
        let root = try fixture()
        XCTAssertEqual(chmod(root, 0o500), 0)
        defer { _ = chmod(root, 0o700) }
        try XCTSkipIf(geteuid() == 0, "root bypasses directory write checks; deterministic syscall failure injection is covered in DaemonSocketTests")
        do { _ = try await start(root + "/new/s"); XCTFail("mkdirat should fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("mkdirat"), "\(error)") }
    }

    func testClientSocketOwnerDoesNotChangeDaemonAuthorization() async throws {
        let root = try fixture()
        let transport = try await start(root + "/s", pin: SocketOwner(String(geteuid() &+ 4242)))
        let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: transport.path)))
        try await proxy.connect()
        _ = try await PostProxy(proxy: proxy).listAPIKeys()
        await proxy.disconnect()
    }
}

final class PostDaemonCrossUserTests: XCTestCase {
    private func acceptance(_ scenario: String) throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["POST_RUN_DISPOSABLE_CROSS_USER_TESTS"] == "1",
                          "Missing explicit opt-in and operator-authorized disposable Linux environment; real distinct-UID acceptance is unverified.")
        #if os(Linux)
        try XCTSkipUnless(geteuid() == 0, "Disposable Linux root and UID/GID switching capabilities required")
        for key in ["POST_CROSS_USER_AUTHORIZATION_RECORD", "POST_CROSS_USER_ENVIRONMENT_ID", "POST_CROSS_USER_FIXTURE_ROOT",
                    "POST_CROSS_USER_POST", "POST_CROSS_USER_SERVICE_UID", "POST_CROSS_USER_MEMBER_UID",
                    "POST_CROSS_USER_OUTSIDER_UID", "POST_CROSS_USER_ADMIN_GID"] {
            try XCTSkipIf(env[key]?.isEmpty != false, "Missing \(key); root or opt-in alone does not authorize privileged fixtures")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.arguments = ["python3", root.appendingPathComponent("Scripts/test-cross-user.py").path, scenario]
        process.environment = env
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "scenario=\(scenario); inspect retained disposable fixture logs")
        #else
        throw XCTSkip("Requires an operator-authorized disposable Linux environment, setpriv, root and isolated NSS homes; this host is not eligible")
        #endif
    }

    func testFreshGroupDirectoryAccessMatrix() throws { try acceptance("fresh") }
    func testPrecreatedGroupDirectoryAccessMatrix() throws { try acceptance("precreated") }
    func testRestrictiveUmaskAccessMatrix() throws { try acceptance("umask") }
    func testGroupUnsetAccessMatrix() throws { try acceptance("unset") }
    func testCrossUserStartupNegativeCases() throws { try acceptance("negative") }
    func testCrossUserClientReplacementCases() throws { try acceptance("replacement") }
}
