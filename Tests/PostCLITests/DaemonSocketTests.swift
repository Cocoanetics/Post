#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import PostServer

/// Where the daemon's socket lives (`DaemonSocket`), which daemon and CLI share.
final class DaemonSocketTests: XCTestCase {
    private let home = URL(fileURLWithPath: "/home/alice", isDirectory: true)

    func testConfiguredPathComesFirst() throws {
        let path = try DaemonSocket.path(
            configuredPath: "/run/post/postd.sock",
            environment: ["XDG_RUNTIME_DIR": "/run/user/1000"],
            homeDirectory: home,
            usesXDGRuntimeDirectory: true)
        XCTAssertEqual(path, "/run/post/postd.sock")
    }

    func testConfiguredPathExpandsTilde() throws {
        let path = try DaemonSocket.path(configuredPath: "~/sockets/post.sock", environment: [:], homeDirectory: home)
        XCTAssertEqual(path, "/home/alice/sockets/post.sock")
    }

    func testConfiguredRelativePathIsRejected() {
        XCTAssertThrowsError(try DaemonSocket.path(configuredPath: "post.sock", environment: [:], homeDirectory: home)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .relativePath(path: "post.sock"))
        }
    }

    func testBlankConfiguredPathIsIgnored() throws {
        let path = try DaemonSocket.path(configuredPath: "  ", environment: [:], homeDirectory: home, usesXDGRuntimeDirectory: false)
        XCTAssertEqual(path, "/home/alice/.post/postd.sock")
    }

    func testXDGRuntimeDirectoryOnLinux() throws {
        let path = try DaemonSocket.path(
            configuredPath: nil,
            environment: ["XDG_RUNTIME_DIR": "/run/user/1000"],
            homeDirectory: home,
            usesXDGRuntimeDirectory: true)
        XCTAssertEqual(path, "/run/user/1000/post/postd.sock")
    }

    func testXDGRuntimeDirectoryIgnoredWhereNotUsed() throws {
        let path = try DaemonSocket.path(
            configuredPath: nil,
            environment: ["XDG_RUNTIME_DIR": "/run/user/1000"],
            homeDirectory: home,
            usesXDGRuntimeDirectory: false)
        XCTAssertEqual(path, "/home/alice/.post/postd.sock")
    }

    func testRelativeOrEmptyXDGRuntimeDirectoryIsIgnored() throws {
        for value in ["", "relative/dir"] {
            let path = try DaemonSocket.path(
                configuredPath: nil,
                environment: ["XDG_RUNTIME_DIR": value],
                homeDirectory: home,
                usesXDGRuntimeDirectory: true)
            XCTAssertEqual(path, "/home/alice/.post/postd.sock", "XDG_RUNTIME_DIR=\(value)")
        }
    }

    func testHomeFolderDefault() throws {
        let path = try DaemonSocket.path(configuredPath: nil, environment: [:], homeDirectory: home, usesXDGRuntimeDirectory: false)
        XCTAssertEqual(path, "/home/alice/.post/postd.sock")
    }

    func testPlatformLimit() {
        #if canImport(Darwin)
        XCTAssertEqual(DaemonSocket.maximumPathLength, 103)
        #else
        XCTAssertEqual(DaemonSocket.maximumPathLength, 107)
        #endif
    }

    func testPathAtTheLimitFitsAndOneByteMoreFails() throws {
        let limit = DaemonSocket.maximumPathLength
        let prefix = "/s/"
        let fitting = prefix + String(repeating: "a", count: limit - prefix.utf8.count)
        XCTAssertEqual(fitting.utf8.count, limit)
        XCTAssertEqual(try DaemonSocket.path(configuredPath: fitting, environment: [:], homeDirectory: home), fitting)

        let tooLong = fitting + "a"
        XCTAssertThrowsError(try DaemonSocket.path(configuredPath: tooLong, environment: [:], homeDirectory: home)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .pathTooLong(path: tooLong, length: limit + 1, limit: limit))
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("at most \(limit)"), message)
            XCTAssertTrue(message.contains("socketPath"), message)
        }
    }

    func testLongHomeFolderFailsClearly() {
        let deepHome = URL(fileURLWithPath: "/" + String(repeating: "h", count: 120), isDirectory: true)
        XCTAssertThrowsError(try DaemonSocket.path(configuredPath: nil, environment: [:], homeDirectory: deepHome, usesXDGRuntimeDirectory: false)) { error in
            guard case .pathTooLong? = error as? DaemonSocketError else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }

    /// Typical homes stay far below the limit: /Users/<name>/.post/postd.sock.
    func testDefaultLeavesRoomForLongUserNames() throws {
        let macHome = URL(fileURLWithPath: "/Users/" + String(repeating: "n", count: 60), isDirectory: true)
        let path = try DaemonSocket.path(configuredPath: nil, environment: [:], homeDirectory: macHome, usesXDGRuntimeDirectory: false)
        XCTAssertLessThanOrEqual(path.utf8.count, 103)
    }

    func testPrepareDirectoryCreatesOwnerOnlyFolder() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("post-sock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let socket = base.appendingPathComponent("nested/postd.sock").path

        try DaemonSocket.prepareDirectory(forSocketAt: socket)

        let attributes = try FileManager.default.attributesOfItem(atPath: base.appendingPathComponent("nested").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        // An existing folder is fine and left alone.
        XCTAssertNoThrow(try DaemonSocket.prepareDirectory(forSocketAt: socket))
    }

    func testPrepareDirectoryRejectsAFileInTheWay() throws {
        let file = URL(fileURLWithPath: try shortFixture()).appendingPathComponent("file")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: file) }

        XCTAssertThrowsError(try DaemonSocket.prepareDirectory(forSocketAt: file.appendingPathComponent("postd.sock").path)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .notADirectory(path: file.path))
        }
    }

    func testSocketPathSettingNeedsNoServers() throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("post-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }

        XCTAssertNil(try PostConfiguration.socketPathSetting(in: file), "no file, no setting")

        try Data(#"{"socketPath": "/run/post/postd.sock"}"#.utf8).write(to: file)
        XCTAssertEqual(try PostConfiguration.socketPathSetting(in: file), "/run/post/postd.sock")
        XCTAssertEqual(try DaemonSocket.resolvedPath(configurationFile: file), "/run/post/postd.sock")

        try Data(#"{"servers": {}}"#.utf8).write(to: file)
        XCTAssertNil(try PostConfiguration.socketPathSetting(in: file))
    }

    func testConfigurationDecodesSocketPath() throws {
        let json = #"{"servers": {"work": {}}, "httpPort": 8080, "socketPath": "~/p.sock"}"#
        let configuration = try JSONDecoder().decode(PostConfiguration.self, from: Data(json.utf8))
        XCTAssertEqual(configuration.socketPath, "~/p.sock")
        XCTAssertEqual(configuration.httpPort, 8080)
    }

    // MARK: - Hardening (#71)

    private func makeFolder(mode: mode_t) throws -> String {
        let root = try shortFixture()
        let path = root + "/directory"
        XCTAssertEqual(mkdir(path, mode), 0)
        XCTAssertEqual(chmod(path, mode), 0)
        return path
    }

    func testOwnerOnlyAndReadableFoldersPass() throws {
        for mode: mode_t in [0o700, 0o750, 0o755] {
            let folder = try makeFolder(mode: mode)
            XCTAssertNoThrow(try DaemonSocket.validateDirectory(forSocketAt: folder + "/postd.sock"), "mode \(String(mode, radix: 8))")
        }
    }

    func testFolderWritableByGroupOrOthersIsRefused() throws {
        for mode: mode_t in [0o770, 0o702, 0o777, 0o1777, 0o1770] {
            let folder = try makeFolder(mode: mode)
            XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: folder + "/postd.sock"), "mode \(String(mode, radix: 8))") { error in
                XCTAssertEqual(error as? DaemonSocketError, .directoryWritableByOthers(path: folder, mode: UInt32(mode)))
                XCTAssertTrue(error.localizedDescription.contains(folder), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(String(mode, radix: 8)), error.localizedDescription)
            }
        }
    }

    /// /tmp is world-writable with the sticky bit: still not a place for the daemon's socket.
    func testStickyTmpIsRefused() {
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: "/tmp/postd.sock")) { error in
            guard case .directoryWritableByOthers? = error as? DaemonSocketError else {
                return XCTFail("unexpected \(error)")
            }
        }
    }

    func testFolderOfAnotherUserIsRefused() throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "as root every folder is owned by root, which is allowed")
        let folder = try makeFolder(mode: 0o700)
        let stranger = me &+ 4242
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: folder + "/postd.sock", ownerUID: stranger)) { error in
            guard case .directoryWrongOwner? = error as? DaemonSocketError else { return XCTFail("unexpected \(error)") }
        }
    }

    func testRootOwnedFolderPasses() throws {
        // "/" belongs to root and is not writable by group or others.
        XCTAssertNoThrow(try DaemonSocket.validateDirectory(forSocketAt: "/postd.sock", ownerUID: 4242))
    }

    func testSocketOwnerCheck() throws {
        let folder = try makeFolder(mode: 0o700)
        let missing = folder + "/missing.sock"
        XCTAssertThrowsError(try DaemonSocket.verifySocketOwner(at: missing)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .socketMissing(path: missing))
        }

        let file = folder + "/file.sock"
        FileManager.default.createFile(atPath: file, contents: Data())
        XCTAssertThrowsError(try DaemonSocket.verifySocketOwner(at: file)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .notASocket(path: file))
        }

        // A symbolic link to a socket is refused too: lstat looks at the link itself.
        let link = folder + "/link.sock"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: file)
        XCTAssertThrowsError(try DaemonSocket.verifySocketOwner(at: link)) { error in
            XCTAssertEqual(error as? DaemonSocketError, .notASocket(path: link))
        }
    }

    func testSocketOwnedByAnotherUserIsRefused() throws {
        let me = UInt32(geteuid())
        try XCTSkipIf(me == 0, "as root the socket is owned by root, which is allowed")
        var template = Array("/tmp/postown.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else { throw POSIXError(.EIO) }
        let folder = String(cString: created)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/s.sock"

        try makeUnlistenedSocket(at: path)

        XCTAssertNoThrow(try DaemonSocket.verifySocketOwner(at: path), "our own socket")
        let stranger = me &+ 4242
        XCTAssertThrowsError(try DaemonSocket.verifySocketOwner(at: path, currentUID: stranger)) { error in
            guard case .directoryWrongOwner? = error as? DaemonSocketError else { return XCTFail("unexpected \(error)") }
        }
    }
}

extension DaemonSocketTests {
    private func shortFixture(mode: mode_t = 0o700) throws -> String {
        var template = Array("/tmp/post96.XXXXXX".utf8CString)
        guard let pointer = mkdtemp(&template) else { throw POSIXError(.EIO) }
        let path = URL(fileURLWithPath: String(cString: pointer)).resolvingSymlinksInPath().path
        XCTAssertEqual(chmod(path, mode), 0)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
        return try DaemonSocket.trustedDirectory(for: path + "/s").directory
    }

    private func metadata(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw POSIXError(.EIO) }
        return info
    }

    func testFreshDirectoryModesIgnoreUmask() throws {
        let variable = "POST_TEST_DIRECTORY_UMASK"
        if let text = ProcessInfo.processInfo.environment[variable], let mask = UInt16(text, radix: 8) {
            _ = umask(mode_t(mask)) // This branch runs only in an isolated XCTest subprocess.
            let root = try shortFixture(mode: 0o755)
            for group in [nil, UInt32(getegid())] as [UInt32?] {
                let branch = root + (group == nil ? "/owner" : "/group")
                try DaemonSocket.prepareDirectory(forSocketAt: branch + "/nested/s", groupID: group)
                for path in [branch, branch + "/nested"] {
                    let info = try metadata(path)
                    XCTAssertEqual(info.st_mode & 0o7777, group == nil ? 0o700 : 0o750, "umask=\(text), group=\(String(describing: group)), path=\(path)")
                    XCTAssertEqual(info.st_uid, geteuid())
                    if let group { XCTAssertEqual(info.st_gid, group) }
                }
            }
            return
        }
        for mask in ["000", "077"] {
            let child = Process()
            var environment = ProcessInfo.processInfo.environment
            environment[variable] = mask
            child.environment = environment
            #if os(macOS)
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest", "PostCLITests.DaemonSocketTests/testFreshDirectoryModesIgnoreUmask",
                               Bundle(for: DaemonSocketTests.self).bundleURL.path]
            #else
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["PostCLITests.DaemonSocketTests/testFreshDirectoryModesIgnoreUmask"]
            #endif
            let output = Pipe()
            child.standardOutput = output
            child.standardError = output
            try child.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0, "umask=\(mask): \(String(decoding: data, as: UTF8.self))")
        }
    }

    func testExistingDirectoriesAreValidatedWithoutMutation() throws {
        let root = try shortFixture(mode: 0o755)
        let group = UInt32(getegid())
        for mode: mode_t in [0o700, 0o750, 0o755, 0o770, 0o777, 0o1777] {
            let directory = root + "/m\(mode)"
            XCTAssertEqual(mkdir(directory, mode), 0)
            XCTAssertEqual(chown(directory, geteuid(), getegid()), 0)
            XCTAssertEqual(chmod(directory, mode), 0)
            let before = try metadata(directory)
            if mode == 0o750 || mode == 0o755 {
                XCTAssertNoThrow(try DaemonSocket.prepareDirectory(forSocketAt: directory + "/s", groupID: group))
            } else {
                XCTAssertThrowsError(try DaemonSocket.prepareDirectory(forSocketAt: directory + "/s", groupID: group))
            }
            let after = try metadata(directory)
            XCTAssertTrue(TrustedPath.same(before, after), "mode=\(String(mode, radix: 8))")
        }
    }

    func testAncestorTrustAndGroupTraversal() throws {
        let root = try shortFixture()
        let safe = root + "/safe"
        XCTAssertEqual(mkdir(safe, 0o700), 0)
        XCTAssertNoThrow(try DaemonSocket.validateDirectory(forSocketAt: safe + "/s"))
        XCTAssertThrowsError(try DaemonSocket.prepareDirectory(forSocketAt: safe + "/s", groupID: UInt32(getegid())))
        XCTAssertEqual(chmod(root, 0o777), 0)
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: safe + "/s"))
        XCTAssertEqual(chmod(root, 0o1777), 0)
        XCTAssertNoThrow(try DaemonSocket.validateDirectory(forSocketAt: safe + "/s"), "sticky ancestor protects an existing trusted-owned entry")
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: root + "/absent/s"))
    }

    func testDirectoryPermissionFailuresCleanUpOnlyCreatedEntries() throws {
        let root = try shortFixture(mode: 0o755)
        for operation in ["fchmod", "fchown"] {
            var operations = TrustedPath.Operations()
            if operation == "fchmod" { operations.chmod = { _, _ in errno = EACCES; return -1 } }
            else { operations.chown = { _, _, _ in errno = EPERM; return -1 } }
            XCTAssertThrowsError(try DaemonSocket.trustedDirectory(for: root + "/new/nested/s", groupID: UInt32(getegid()), create: true, operations: operations)) { error in
                XCTAssertTrue(error.localizedDescription.contains(operation), "\(error)")
                XCTAssertTrue(error.localizedDescription.contains("errno"), "\(error)")
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: root))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root + "/new"))
        }
    }

    func testClientSettingsUseOneVerifiedSnapshot() throws {
        let root = try shortFixture()
        let file = URL(fileURLWithPath: root + "/config")
        try Data(#"{"socketPath":"/old/s","socketOwner":0}"#.utf8).write(to: file)
        let snapshot = try PostConfiguration.verifiedClientSocketSettings(in: file) {
            try Data("{\"socketPath\":\"/new/s\",\"socketOwner\":\(geteuid())}".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(snapshot.socketPath, "/old/s")
        XCTAssertEqual(try snapshot.socketOwner?.uid(), 0)
        XCTAssertEqual(try PostConfiguration.clientSocketSettings(in: file).socketPath, "/new/s")
    }

    func testClientSettingsRejectUntrustedPaths() throws {
        let root = try shortFixture()
        let directory = root + "/safe"
        XCTAssertEqual(mkdir(directory, 0o700), 0)
        let file = URL(fileURLWithPath: directory + "/config")
        try Data("{}".utf8).write(to: file)
        XCTAssertNoThrow(try PostConfiguration.clientSocketSettings(in: file))
        XCTAssertEqual(chmod(root, 0o777), 0)
        XCTAssertThrowsError(try PostConfiguration.clientSocketSettings(in: file))
        XCTAssertEqual(chmod(root, 0o700), 0)
        XCTAssertEqual(chmod(file.path, 0o666), 0)
        XCTAssertThrowsError(try PostConfiguration.clientSocketSettings(in: file))
        XCTAssertEqual(chmod(file.path, 0o600), 0)
        let link = URL(fileURLWithPath: directory + "/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try PostConfiguration.clientSocketSettings(in: link))
        XCTAssertThrowsError(try PostConfiguration.clientSocketSettings(in: URL(fileURLWithPath: directory)))
        try Data("{".utf8).write(to: file)
        XCTAssertThrowsError(try PostConfiguration.clientSocketSettings(in: file))
    }

    func testSocketOwnerDecodingAndRoundTrip() throws {
        for scalar in ["0", "\(geteuid())", "\"\(geteuid())\"", "\"root\""] {
            let data = Data("{\"socketPath\":\"/p/s\",\"socketOwner\":\(scalar)}".utf8)
            let configuration = try JSONDecoder().decode(PostConfiguration.self, from: data)
            let copy = configuration.replacingServers([:])
            let roundTrip = try JSONDecoder().decode(PostConfiguration.self, from: JSONEncoder().encode(copy))
            XCTAssertEqual(roundTrip.socketOwner, configuration.socketOwner, scalar)
            XCTAssertEqual(roundTrip.socketPath, "/p/s")
        }
        for scalar in ["true", "false", "-1", "1.5", "4294967295", "4294967296", "\"\"", "\" \"", "\"post-no-such-user-96\"", "{}", "[]"] {
            XCTAssertThrowsError(try JSONDecoder().decode(PostConfiguration.self, from: Data("{\"socketOwner\":\(scalar)}".utf8)), scalar)
        }
    }

    func testSocketTrustInDefaultAndPinnedModes() throws {
        let root = try shortFixture()
        let path = root + "/s"
        try makeUnlistenedSocket(at: path)
        XCTAssertNoThrow(try DaemonSocket.validatedEndpoint(at: path))
        XCTAssertNoThrow(try DaemonSocket.validatedEndpoint(at: path, socketOwner: SocketOwner(String(geteuid()))))
        XCTAssertThrowsError(try DaemonSocket.validatedEndpoint(at: path, socketOwner: SocketOwner(String(geteuid() &+ 4242))))
        XCTAssertEqual(chmod(root, 0o777), 0)
        for pin in [nil, try SocketOwner(String(geteuid()))] {
            XCTAssertThrowsError(try DaemonSocket.validatedEndpoint(at: path, socketOwner: pin))
        }
    }

    func testSystemAliasesAndUntrustedSymlinks() throws {
        let root = try shortFixture()
        let alias = root + "/alias"
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: root)
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: alias + "/s"))
        let loop = root + "/loop"
        try FileManager.default.createSymbolicLink(atPath: loop, withDestinationPath: loop)
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: loop + "/s"))
        XCTAssertThrowsError(try DaemonSocket.path(configuredPath: root + "/../s"))
        XCTAssertThrowsError(try DaemonSocket.path(configuredPath: root + "/s\0"))
        #if os(macOS)
        let viaAlias = "/tmp/" + URL(fileURLWithPath: root).lastPathComponent + "/s"
        XCTAssertNoThrow(try DaemonSocket.validateDirectory(forSocketAt: viaAlias))
        #endif
    }

    func testContainingDirectoryReplacementAtEveryBoundary() throws {
        // These are deterministic inspection-race unit tests. Distinct-UID replacement
        // attempts belong to the separately gated cross-user acceptance matrix.
        for stage in ["lookup", "open", "fstat"] {
            for pin in [nil, try SocketOwner(String(geteuid()))] {
                let root = try shortFixture()
                let directory = root + "/safe"
                XCTAssertEqual(mkdir(directory, 0o700), 0)
                try makeUnlistenedSocket(at: directory + "/s")
                var triggered = false
                var operations = TrustedPath.Operations()
                operations.boundary = { boundary, path in
                    if !triggered && boundary == stage && path == directory {
                        triggered = true
                        XCTAssertEqual(chmod(directory, 0o777), 0)
                    }
                }
                XCTAssertThrowsError(try DaemonSocket.validatedEndpoint(at: directory + "/s", socketOwner: pin, currentUID: UInt32(geteuid()), operations: operations), "stage=\(stage), pin=\(String(describing: pin))")
                XCTAssertTrue(triggered)
            }
        }
    }

    func testEndpointReplacementAtEveryBoundary() throws {
        for stage in ["lookup", "open", "fstat", "endpoint"] {
            for pin in [nil, try SocketOwner(String(geteuid()))] {
                let root = try shortFixture()
                let path = root + "/s"
                try makeUnlistenedSocket(at: path)
                var replaced = false
                var operations = TrustedPath.Operations()
                operations.boundary = { boundary, inspected in
                    if !replaced && boundary == stage && inspected == (stage == "endpoint" ? path : root) {
                        replaced = true
                        XCTAssertEqual(unlink(path), 0)
                        XCTAssertEqual(symlink("/dev/null", path), 0)
                    }
                }
                XCTAssertThrowsError(try DaemonSocket.validatedEndpoint(at: path, socketOwner: pin,
                    currentUID: UInt32(geteuid()), operations: operations), "stage=\(stage), pin=\(String(describing: pin))")
                XCTAssertTrue(replaced)
            }
        }
        // These are inspection substitutions by the fixture owner. They do not prove
        // exclusion of a distinct UID or promise containment of a trusted writer.
    }

    #if os(macOS)
    func testACLMutationGrantsAreRefused() throws {
        let root = try shortFixture()
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/chmod")
        command.arguments = ["+a", "everyone allow add_file,delete_child", root]
        try command.run()
        command.waitUntilExit()
        XCTAssertEqual(command.terminationStatus, 0)
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: root + "/s")) { error in
            XCTAssertTrue(error.localizedDescription.contains("ACL"), "\(error)")
        }
    }
    #endif
}

extension DaemonSocketTests {
    func testUnavailableACLInspectionFailsClearly() {
        XCTAssertThrowsError(try TrustedPath.checkACL(-1, path: "invalid descriptor")) { error in
            XCTAssertTrue(error.localizedDescription.contains("ACL inspection unavailable"))
            XCTAssertTrue(error.localizedDescription.contains("errno"))
        }
    }

    #if os(Linux)
    func testLinuxExtendedACLIsRefused() throws {
        let tool = ["/usr/bin/setfacl", "/bin/setfacl"].first { FileManager.default.isExecutableFile(atPath: $0) }
        let executable = try XCTUnwrap(tool, "setfacl is required to exercise Linux POSIX ACL protection")
        let root = try shortFixture()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-m", "u:65534:rwx", root]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        // Clear mode write bits while retaining an extended ACL entry.
        XCTAssertEqual(chmod(root, 0o700), 0)
        XCTAssertThrowsError(try DaemonSocket.validateDirectory(forSocketAt: root + "/s"))
    }
    #endif
}
