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
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("post-sock-file-\(UUID().uuidString)")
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
        let path = NSTemporaryDirectory() + "post-sockdir-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(path, mode), 0)
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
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
            XCTAssertEqual(error as? DaemonSocketError, .directoryWrongOwner(path: folder, owner: me, expected: stranger))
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
            XCTAssertEqual(error as? DaemonSocketError, .socketWrongOwner(path: path, owner: me, expected: stranger))
            XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), error.localizedDescription)
        }
    }
}

