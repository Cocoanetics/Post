import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import PostServer

/// 32 random bytes, as a key.
private func randomKey() -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
}

// MARK: - Shared behaviour

/// What every `SecretStore` backend must do; run against memory and the encrypted file.
/// (The Keychain backend is covered by KeychainCredentialStoreTests and
/// KeychainOAuthCompatibilityTests, which use the real login keychain.)
private func assertBehavesAsSecretStore(_ store: any SecretStore, file: StaticString = #filePath, line: UInt = #line) throws {
    XCTAssertNil(try store.read(.imapLogin, account: "work"), file: file, line: line)
    XCTAssertEqual(try store.list(.imapLogin), [], file: file, line: line)
    XCTAssertFalse(try store.delete(.imapLogin, account: "work"), file: file, line: line)
    XCTAssertFalse(try store.updateData(Data("x".utf8), kind: .imapLogin, account: "work", requireOAuth: false), file: file, line: line)

    let password = SecretItem(
        kind: .imapLogin, account: "work",
        attributes: SecretAttributes(host: "imap.example.com", port: 143, username: "me", security: .starttls),
        data: Data("hunter2".utf8))
    try store.write(password)
    XCTAssertEqual(try store.read(.imapLogin, account: "work"), password, file: file, line: line)

    // Kinds are separate namespaces.
    XCTAssertNil(try store.read(.smtpLogin, account: "work"), file: file, line: line)
    let smtp = SecretItem(kind: .smtpLogin, account: "work", attributes: SecretAttributes(host: "smtp.example.com", port: 465, username: "me"), data: Data("s".utf8))
    try store.write(smtp)
    XCTAssertEqual(try store.list(.smtpLogin), [smtp.entry], file: file, line: line)
    XCTAssertEqual(try store.list(.imapLogin), [password.entry], file: file, line: line)

    // updateData keeps attributes; requireOAuth skips password items.
    XCTAssertFalse(try store.updateData(Data("oauth".utf8), kind: .imapLogin, account: "work", requireOAuth: true), file: file, line: line)
    XCTAssertTrue(try store.updateData(Data("new".utf8), kind: .imapLogin, account: "work", requireOAuth: false), file: file, line: line)
    var updated = password
    updated.data = Data("new".utf8)
    XCTAssertEqual(try store.read(.imapLogin, account: "work"), updated, file: file, line: line)

    // Writing replaces the whole item, attributes included.
    let oauth = SecretItem(
        kind: .imapLogin, account: "work",
        attributes: SecretAttributes(host: "imap.gmail.com", port: 993, username: "me@example.com", isOAuth: true),
        data: Data("{}".utf8))
    try store.write(oauth)
    XCTAssertEqual(try store.read(.imapLogin, account: "work"), oauth, file: file, line: line)
    XCTAssertTrue(try store.updateData(Data("{\"a\":1}".utf8), kind: .imapLogin, account: "work", requireOAuth: true), file: file, line: line)
    XCTAssertEqual(try store.read(.imapLogin, account: "work")?.attributes, oauth.attributes, file: file, line: line)

    try store.write(SecretItem(kind: .apiKey, account: "token", data: Data("{}".utf8)))
    XCTAssertEqual(try store.list(.apiKey).map(\.account), ["token"], file: file, line: line)

    XCTAssertTrue(try store.delete(.imapLogin, account: "work"), file: file, line: line)
    XCTAssertNil(try store.read(.imapLogin, account: "work"), file: file, line: line)
    XCTAssertEqual(try store.list(.smtpLogin).count, 1, file: file, line: line)
}

/// A fresh, private temporary folder; the store goes into a subfolder it creates itself.
private func makeTemporaryDirectory(_ test: XCTestCase) throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("post-secrets-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    test.addTeardownBlock { try? FileManager.default.removeItem(at: base) }
    return base
}

private func mode(of url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private func setMode(_ mode: Int, of url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

final class InMemorySecretStoreTests: XCTestCase {
    func testBehavesAsSecretStore() throws {
        try assertBehavesAsSecretStore(InMemorySecretStore())
    }
}

// MARK: - Encrypted file

final class FileSecretStoreTests: XCTestCase {
    private func makeStore(credentialsDirectory: URL? = nil) throws -> FileSecretStore {
        let directory = try makeTemporaryDirectory(self).appendingPathComponent("post", isDirectory: true)
        return FileSecretStore(directory: directory, credentialsDirectory: credentialsDirectory)
    }

    func testBehavesAsSecretStore() throws {
        try assertBehavesAsSecretStore(try makeStore())
    }

    func testRoundTripAcrossInstancesAndCreatesPrivateFiles() throws {
        let store = try makeStore()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path), "reading must not create anything")
        XCTAssertNil(try store.read(.apiKey, account: "t"))
        XCTAssertFalse(try store.delete(.apiKey, account: "t"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory.path), "a no-op delete must not create anything")

        let item = SecretItem(kind: .apiKey, account: "t", data: Data("top secret value".utf8))
        try store.write(item)

        XCTAssertEqual(try mode(of: store.directory), 0o700)
        XCTAssertEqual(try mode(of: store.keyFileURL), 0o600)
        XCTAssertEqual(try mode(of: store.storeURL), 0o600)

        let reopened = FileSecretStore(directory: store.directory, credentialsDirectory: nil)
        XCTAssertEqual(try reopened.read(.apiKey, account: "t"), item)

        let raw = try Data(contentsOf: store.storeURL)
        XCTAssertEqual(raw.prefix(8), Data("POSTSEC1".utf8))
        XCTAssertNil(raw.range(of: Data("top secret value".utf8)), "the store must not contain the secret in plain text")
        XCTAssertNil(raw.range(of: Data("api-key".utf8)), "the store must not reveal what it holds")

        let keyText = try String(contentsOf: store.keyFileURL, encoding: .utf8)
        XCTAssertEqual(Data(base64Encoded: keyText.trimmingCharacters(in: .whitespacesAndNewlines))?.count, 32)
    }

    func testWrongKeyIsReportedAndNothingIsOverwritten() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        let sealed = try Data(contentsOf: store.storeURL)

        // Replace the key, keeping the file private.
        let otherKey = randomKey().base64EncodedString()
        try Data(otherKey.utf8).write(to: store.keyFileURL)
        try setMode(0o600, of: store.keyFileURL)

        XCTAssertThrowsError(try store.read(.apiKey, account: "t")) { error in
            XCTAssertEqual(error as? SecretStoreError, .cannotDecrypt(path: store.storeURL.path))
        }
        XCTAssertThrowsError(try store.write(SecretItem(kind: .apiKey, account: "u", data: Data()))) { error in
            XCTAssertEqual(error as? SecretStoreError, .cannotDecrypt(path: store.storeURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: store.storeURL), sealed, "a failed write must leave the store alone")
    }

    func testMissingKeyIsReported() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        try FileManager.default.removeItem(at: store.keyFileURL)

        XCTAssertThrowsError(try store.list(.apiKey)) { error in
            XCTAssertEqual(error as? SecretStoreError, .missingKey(storePath: store.storeURL.path, keyPath: store.keyFileURL.path))
        }
        XCTAssertThrowsError(try store.write(SecretItem(kind: .apiKey, account: "u", data: Data()))) { error in
            XCTAssertEqual(error as? SecretStoreError, .missingKey(storePath: store.storeURL.path, keyPath: store.keyFileURL.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.keyFileURL.path), "a new key must not replace a lost one")
    }

    func testTamperedStoreIsReported() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        var sealed = try Data(contentsOf: store.storeURL)
        sealed[sealed.count - 1] ^= 0x01
        try sealed.write(to: store.storeURL)
        try setMode(0o600, of: store.storeURL)

        XCTAssertThrowsError(try store.read(.apiKey, account: "t")) { error in
            XCTAssertEqual(error as? SecretStoreError, .cannotDecrypt(path: store.storeURL.path))
        }
    }

    func testRefusesFolderOthersCanAccess() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        try setMode(0o755, of: store.directory)

        XCTAssertThrowsError(try store.read(.apiKey, account: "t")) { error in
            guard case .insecurePermissions(let path, _, let fix)? = error as? SecretStoreError else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(path, store.directory.path)
            XCTAssertEqual(fix, "chmod 700 \(store.directory.path)")
        }
        XCTAssertThrowsError(try store.write(SecretItem(kind: .apiKey, account: "u", data: Data())))

        // An existing folder that is too open is refused before anything is written into it.
        let fresh = try makeTemporaryDirectory(self).appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o750])
        let freshStore = FileSecretStore(directory: fresh, credentialsDirectory: nil)
        XCTAssertThrowsError(try freshStore.write(SecretItem(kind: .apiKey, account: "t", data: Data())))
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshStore.keyFileURL.path))
    }

    func testRefusesKeyOrStoreOthersCanRead() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))

        for url in [store.keyFileURL, store.storeURL] {
            for badMode in [0o644, 0o640, 0o604, 0o620] {
                try setMode(badMode, of: url)
                XCTAssertThrowsError(try store.read(.apiKey, account: "t"), "\(url.lastPathComponent) \(String(badMode, radix: 8))") { error in
                    guard case .insecurePermissions(let path, _, _)? = error as? SecretStoreError else {
                        return XCTFail("unexpected error \(error)")
                    }
                    XCTAssertEqual(path, url.path)
                }
            }
            try setMode(0o600, of: url)
        }
        // Stricter than 0600 is fine.
        try setMode(0o400, of: store.keyFileURL)
        XCTAssertNotNil(try store.read(.apiKey, account: "t"))
    }

    func testRefusesSymlinkedStore() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        let elsewhere = store.directory.deletingLastPathComponent().appendingPathComponent("elsewhere.enc")
        try FileManager.default.moveItem(at: store.storeURL, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: store.storeURL, withDestinationURL: elsewhere)

        XCTAssertThrowsError(try store.read(.apiKey, account: "t")) { error in
            XCTAssertEqual(error as? SecretStoreError, .unexpectedFileType(path: store.storeURL.path))
        }
    }

    func testWritesReplaceTheFileAtomically() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .apiKey, account: "a", data: Data("1".utf8)))
        let before = try Data(contentsOf: store.storeURL)

        // A reader that opened the old file keeps seeing all of it: the new
        // contents arrive as a different file renamed over the path.
        let reader = try FileHandle(forReadingFrom: store.storeURL)
        defer { try? reader.close() }
        let inodeBefore = try FileManager.default.attributesOfItem(atPath: store.storeURL.path)[.systemFileNumber] as? NSNumber

        try store.write(SecretItem(kind: .apiKey, account: "b", data: Data("2".utf8)))

        let inodeAfter = try FileManager.default.attributesOfItem(atPath: store.storeURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotEqual(inodeBefore, inodeAfter)
        XCTAssertEqual(try reader.readToEnd(), before)
        XCTAssertEqual(try mode(of: store.storeURL), 0o600)
        XCTAssertEqual(Set(try store.list(.apiKey).map(\.account)), ["a", "b"])

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
            .filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [], "no temporary files may be left behind")
    }

    func testConcurrentWritesAreNotLost() throws {
        let store = try makeStore()
        let other = FileSecretStore(directory: store.directory, credentialsDirectory: nil)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            let target = index.isMultiple(of: 2) ? store : other
            do {
                try target.write(SecretItem(kind: .apiKey, account: "k\(index)", data: Data("\(index)".utf8)))
            } catch {
                XCTFail("write \(index) failed: \(error)")
            }
        }
        XCTAssertEqual(try store.list(.apiKey).count, 40)
    }

    func testKeyFromSystemdCredentialsDirectory() throws {
        let credentials = try makeTemporaryDirectory(self)
        let keyURL = credentials.appendingPathComponent(FileSecretStore.credentialName)
        let raw = randomKey()
        try raw.write(to: keyURL)
        try setMode(0o400, of: keyURL)

        let store = try makeStore(credentialsDirectory: credentials)
        try store.write(SecretItem(kind: .apiKey, account: "t", data: Data("v".utf8)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.keyFileURL.path), "no key file when systemd provides the key")

        // The same key as hex text opens the same store.
        let hex = raw.map { String(format: "%02x", $0) }.joined()
        try setMode(0o600, of: keyURL)
        try Data((hex + "\n").utf8).write(to: keyURL)
        XCTAssertEqual(try store.read(.apiKey, account: "t")?.data, Data("v".utf8))

        // Without the credential, the store can't be opened.
        let withoutCredential = FileSecretStore(directory: store.directory, credentialsDirectory: nil)
        XCTAssertThrowsError(try withoutCredential.read(.apiKey, account: "t")) { error in
            XCTAssertEqual(error as? SecretStoreError, .missingKey(storePath: store.storeURL.path, keyPath: store.keyFileURL.path))
        }

        // A credential others can read is refused.
        try setMode(0o604, of: keyURL)
        XCTAssertThrowsError(try store.read(.apiKey, account: "t"))
    }

    func testParseKeyAcceptsRawBase64AndHex() throws {
        let raw = Data((0..<32).map { UInt8($0) })
        for encoded in [raw, Data(raw.base64EncodedString().utf8), Data((raw.map { String(format: "%02X", $0) }.joined() + "\n").utf8)] {
            XCTAssertEqual(try FileSecretStore.parseKey(encoded, path: "k"), raw)
        }
        XCTAssertThrowsError(try FileSecretStore.parseKey(Data("short".utf8), path: "k")) { error in
            XCTAssertEqual(error as? SecretStoreError, .invalidKey(path: "k"))
        }
    }

    func testDefaultDirectory() {
        XCTAssertEqual(FileSecretStore.defaultDirectory(environment: ["POST_SECRETS_DIR": "/var/lib/post", "XDG_DATA_HOME": "/x"]).path, "/var/lib/post")
        XCTAssertEqual(FileSecretStore.defaultDirectory(environment: ["XDG_DATA_HOME": "/x/data"]).path, "/x/data/post")
        XCTAssertEqual(FileSecretStore.defaultDirectory(environment: ["XDG_DATA_HOME": "relative"]).path,
                       FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/post").path)
        XCTAssertEqual(FileSecretStore.defaultCredentialsDirectory(environment: ["CREDENTIALS_DIRECTORY": "/run/credentials/postd.service"])?.path,
                       "/run/credentials/postd.service")
        XCTAssertNil(FileSecretStore.defaultCredentialsDirectory(environment: [:]))
    }

    func testErrorsNeverContainSecretValues() throws {
        let store = try makeStore()
        try store.write(SecretItem(kind: .imapLogin, account: "work", attributes: SecretAttributes(host: "h", username: "u"), data: Data("p4ssw0rd".utf8)))
        try setMode(0o644, of: store.storeURL)
        XCTAssertThrowsError(try store.read(.imapLogin, account: "work")) { error in
            XCTAssertFalse(String(describing: error).contains("p4ssw0rd"))
            XCTAssertFalse(error.localizedDescription.contains("p4ssw0rd"))
        }
    }
}

// MARK: - Typed layers

final class APIKeyStoreTests: XCTestCase {
    func testCreateListAllowDelete() throws {
        let secrets = InMemorySecretStore()
        let store = APIKeyStore(store: secrets)
        XCTAssertEqual(try store.listKeys(), [])

        let record = try store.createKey(allowedServerIDs: [" work ", "home", "work", ""], scopes: ["SMTP", "imap", "bogus"])
        XCTAssertEqual(record.allowedServerIDs, ["home", "work"])
        XCTAssertEqual(record.scopes, ["imap", "smtp"])
        XCTAssertNotNil(UUID(uuidString: record.token))
        XCTAssertEqual(record.token, record.token.lowercased())

        XCTAssertEqual(try store.allowedServerIDs(forToken: " \(record.token.uppercased()) "), ["home", "work"])
        XCTAssertNil(try store.allowedServerIDs(forToken: UUID().uuidString))
        XCTAssertThrowsError(try store.allowedServerIDs(forToken: "not-a-uuid"))

        // Stored as one JSON record keyed by the token, the format the Keychain has always held.
        let item = try XCTUnwrap(try secrets.read(.apiKey, account: record.token))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: item.data) as? [String: Any])
        XCTAssertEqual(json["token"] as? String, record.token)
        XCTAssertNotNil(json["createdAt"] as? String, "dates are ISO 8601 strings")

        let older = try store.createKey(allowedServerIDs: ["a"])
        XCTAssertNil(older.scopes)
        XCTAssertEqual(older.effectiveScopes, ["imap"])
        XCTAssertEqual(Set(try store.listKeys().map(\.token)), [record.token, older.token])

        try store.delete(token: record.token.uppercased())
        XCTAssertEqual(try store.listKeys().map(\.token), [older.token])
        XCTAssertThrowsError(try store.delete(token: record.token)) { error in
            guard case .notFound? = error as? APIKeyStore.APIKeyStoreError else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try store.delete(token: "nope")) { error in
            guard case .invalidToken? = error as? APIKeyStore.APIKeyStoreError else { return XCTFail("\(error)") }
        }
    }

    func testReadsRecordsWrittenByEarlierVersions() throws {
        let token = "0f8fad5b-d9cb-469f-a165-70867728950e"
        let legacy = #"{"token":"\#(token)","allowedServerIDs":["work"],"createdAt":"2025-01-02T03:04:05Z"}"#
        let secrets = InMemorySecretStore(items: [
            SecretItem(kind: .apiKey, account: token, data: Data(legacy.utf8)),
            SecretItem(kind: .apiKey, account: "broken", data: Data("not json".utf8))
        ])
        let keys = try APIKeyStore(store: secrets).listKeys()
        XCTAssertEqual(keys.map(\.token), [token], "unreadable records are skipped")
        XCTAssertEqual(keys.first?.effectiveScopes, ["imap"])
    }

    func testWorksOnTheEncryptedFile() throws {
        let directory = try makeTemporaryDirectory(self).appendingPathComponent("post")
        let store = APIKeyStore(store: FileSecretStore(directory: directory, credentialsDirectory: nil))
        let record = try store.createKey(allowedServerIDs: ["work"], scopes: ["smtp"])

        let reopened = APIKeyStore(store: FileSecretStore(directory: directory, credentialsDirectory: nil))
        let loaded = try XCTUnwrap(try reopened.listKeys().first)
        XCTAssertEqual(loaded.token, record.token)
        XCTAssertEqual(loaded.allowedServerIDs, ["work"])
        XCTAssertEqual(loaded.scopes, ["smtp"])
        XCTAssertEqual(loaded.createdAt.timeIntervalSince1970, record.createdAt.timeIntervalSince1970, accuracy: 1, "ISO 8601 keeps whole seconds")
    }
}

final class CredentialStoreTests: XCTestCase {
    private let oauth = OAuthCredentials(
        email: "me@example.com", clientID: "cid", accessToken: "a", refreshToken: "r",
        expiresAt: Date(timeIntervalSince1970: 2_000_000_000),
        tokenEndpoint: URL(string: "https://oauth.example.com/token")!, smtpHost: "smtp.example.com", smtpPort: 465)

    private func runAll(on secrets: any SecretStore) throws {
        let store = CredentialStore(store: secrets)

        try store.store(id: "work", host: "imap.example.com", port: 143, username: "me", password: "pw", security: .starttls)
        let found = try XCTUnwrap(try store.fullCredentials(forLabel: "work"))
        XCTAssertEqual(found.password, "pw")
        XCTAssertEqual(found.credential.port, 143)
        XCTAssertEqual(found.credential.security, .starttls)
        XCTAssertNil(try store.oauthCredentials(forLabel: "work"))
        XCTAssertNil(try store.fullCredentials(forLabel: "work", type: .smtp))
        XCTAssertThrowsError(try store.updateOAuth(label: "work", credentials: oauth), "a password login is not an OAuth login")

        // OAuth replaces the password and is never handed out as one.
        try store.storeOAuth(id: "work", host: "imap.gmail.com", port: 993, credentials: oauth)
        XCTAssertNil(try store.fullCredentials(forLabel: "work"))
        let entry = try XCTUnwrap(try store.oauthCredentials(forLabel: "work"))
        XCTAssertEqual(entry.oauth, oauth)
        XCTAssertEqual(entry.credential.username, "me@example.com")
        XCTAssertEqual(entry.credential.host, "imap.gmail.com")

        var refreshed = oauth
        refreshed.accessToken = "b"
        try OAuthCredentialStore(credentials: store).save(refreshed, for: OAuthCredentialKey(label: "work"))
        XCTAssertEqual(try OAuthCredentialStore(credentials: store).load(OAuthCredentialKey(label: "work")), refreshed)
        XCTAssertEqual(try store.oauthCredentials(forLabel: "work")?.credential.host, "imap.gmail.com", "saving a token keeps the attributes")

        try store.store(id: "home", host: "smtp.example.com", port: 2525, username: "u", password: "s", type: .smtp, security: .tls)
        XCTAssertEqual(try store.list().map(\.id), ["work"])
        let smtp = try store.list(type: .smtp)
        XCTAssertEqual(smtp.map(\.id), ["home"])
        XCTAssertEqual(smtp.first?.security, .tls)
        XCTAssertEqual(smtp.first?.type, .smtp)

        try store.delete(label: "home", type: .smtp)
        XCTAssertThrowsError(try store.delete(label: "home", type: .smtp)) { error in
            guard case .notFoundLabel("home")? = error as? CredentialStore.CredentialStoreError else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try OAuthCredentialStore(credentials: store).save(oauth, for: OAuthCredentialKey(label: "none")))
        XCTAssertNil(try OAuthCredentialStore(credentials: store).load(OAuthCredentialKey(label: "none")))
    }

    func testInMemory() throws {
        try runAll(on: InMemorySecretStore())
    }

    func testEncryptedFile() throws {
        let directory = try makeTemporaryDirectory(self).appendingPathComponent("post")
        try runAll(on: FileSecretStore(directory: directory, credentialsDirectory: nil))
    }

    func testConfigurationPrefersStoreOverInlinePassword() throws {
        let secrets = InMemorySecretStore()
        let store = CredentialStore(store: secrets)
        let inline = PostConfiguration.ServerConfiguration.Credentials(host: "inline.example.com", port: 993, username: "inline", password: "plain")
        let configuration = PostConfiguration(servers: ["work": .init(credentials: inline), "bare": .init()], httpPort: nil)

        XCTAssertEqual(try configuration.resolveCredentials(forServer: "work", store: store).password, "plain")
        XCTAssertThrowsError(try configuration.resolveCredentials(forServer: "bare", store: store))

        try store.store(id: "work", host: "stored.example.com", port: 993, username: "stored", password: "secret")
        let resolved = try configuration.resolveCredentials(forServer: "work", store: store)
        XCTAssertEqual(resolved.host, "stored.example.com")
        XCTAssertEqual(resolved.password, "secret")

        try store.storeOAuth(id: "work", host: "imap.gmail.com", port: 993, credentials: oauth)
        XCTAssertEqual(try configuration.resolveCredentials(forServer: "work", store: store).authentication,
                       .xoauth2(OAuthCredentialKey(label: "work")))
    }

    func testOAuthOutranksRetainedSMTPPassword() async throws {
        let store = CredentialStore(store: InMemorySecretStore())
        try store.store(id: "work", host: "smtp.example.com", port: 465, username: "user", password: "old", type: .smtp)
        try store.storeOAuth(id: "work", host: "imap.example.com", port: 993, credentials: oauth)

        let manager = IMAPConnectionManager(configuration: PostConfiguration(servers: ["work": .init()], httpPort: nil), credentialStore: store)
        let resolved = try await manager.resolveSMTPCredentials(forServer: "work")
        XCTAssertEqual(resolved.authentication, .xoauth2(OAuthCredentialKey(label: "work", service: .imap)))
        XCTAssertEqual(resolved.host, "smtp.example.com")
    }

    /// The token service saves a refreshed token into the encrypted file, so it survives a restart.
    func testRefreshedTokenIsSavedToTheEncryptedFile() async throws {
        let directory = try makeTemporaryDirectory(self).appendingPathComponent("post")
        let store = CredentialStore(store: FileSecretStore(directory: directory, credentialsDirectory: nil))
        var expired = oauth
        expired.expiresAt = Date(timeIntervalSince1970: 1_000)
        try store.storeOAuth(id: "work", host: "imap.gmail.com", port: 993, credentials: expired)

        let service = OAuthTokenService(
            store: OAuthCredentialStore(credentials: store),
            transport: { request in
                let body = try JSONSerialization.data(withJSONObject: ["access_token": "fresh", "expires_in": 3600, "refresh_token": "rotated"])
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            now: { Date(timeIntervalSince1970: 1_000_000) })
        let token = try await service.accessToken(for: OAuthCredentialKey(label: "work"))
        XCTAssertEqual(token, "fresh")

        let reopened = CredentialStore(store: FileSecretStore(directory: directory, credentialsDirectory: nil))
        let saved = try XCTUnwrap(try reopened.oauthCredentials(forLabel: "work")?.oauth)
        XCTAssertEqual(saved.accessToken, "fresh")
        XCTAssertEqual(saved.refreshToken, "rotated")
    }
}
