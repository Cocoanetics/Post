import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Keeps all secrets in one AES-GCM encrypted file; the default where there is no Keychain.
///
/// Layout of `directory` (mode 0700, owned by the user running Post):
///
/// - `secrets.enc` (0600): `POSTSEC1` followed by the AES-GCM sealed box (nonce,
///   ciphertext, tag) of a JSON document holding every item. The 8-byte header is
///   authenticated as associated data.
/// - `secret.key` (0600): the 32-byte key as base64, created on first write. Not used
///   when systemd passes a key as the credential `post-secret-key`
///   (`$CREDENTIALS_DIRECTORY/post-secret-key`, e.g. via `LoadCredentialEncrypted=`).
/// - `secrets.lock`: `flock` target, so a CLI and the daemon don't lose each other's writes.
///
/// Every write goes to a temporary file in the same folder that is then renamed over
/// `secrets.enc`, so readers see either the old or the new store, never a partial one.
/// The store refuses to use a folder, key or store file that other users can access or
/// that belongs to someone else. Secret values never appear in errors or logs.
public final class FileSecretStore: SecretStore, @unchecked Sendable {
    public static let storeFileName = "secrets.enc"
    public static let keyFileName = "secret.key"
    public static let lockFileName = "secrets.lock"
    /// File name of the key inside `$CREDENTIALS_DIRECTORY`.
    public static let credentialName = "post-secret-key"
    /// Environment variable naming the folder, e.g. `/var/lib/post` for a system service.
    public static let directoryEnvironmentVariable = "POST_SECRETS_DIR"

    private static let magic = Data("POSTSEC1".utf8)

    public let directory: URL
    /// Folder systemd passes credentials in, or nil to always use `secret.key`.
    public let credentialsDirectory: URL?

    /// Serializes this process's writes; `secrets.lock` serializes them across processes.
    private let lock = NSLock()

    public init(directory: URL = FileSecretStore.defaultDirectory(), credentialsDirectory: URL? = FileSecretStore.defaultCredentialsDirectory()) {
        self.directory = directory.standardizedFileURL
        self.credentialsDirectory = credentialsDirectory
    }

    /// `$POST_SECRETS_DIR`, else `$XDG_DATA_HOME/post`, else `~/.local/share/post`.
    public static func defaultDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let explicit = environment[directoryEnvironmentVariable], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit, isDirectory: true)
        }
        if let xdg = environment["XDG_DATA_HOME"], xdg.hasPrefix("/") {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("post", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/post", isDirectory: true)
    }

    /// `$CREDENTIALS_DIRECTORY`, set by systemd for a unit with `LoadCredential*=`.
    public static func defaultCredentialsDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let path = environment["CREDENTIALS_DIRECTORY"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    public var storeURL: URL { directory.appendingPathComponent(Self.storeFileName) }
    public var keyFileURL: URL { directory.appendingPathComponent(Self.keyFileName) }
    private var lockURL: URL { directory.appendingPathComponent(Self.lockFileName) }

    public var displayName: String { "the encrypted secret store in \(directory.path)" }

    // MARK: - SecretStore

    public func read(_ kind: SecretKind, account: String) throws -> SecretItem? {
        try load().items.first { $0.kind == kind && $0.account == account }?.item
    }

    public func write(_ item: SecretItem) throws {
        try modify(creatingStore: true) { document in
            document.items.removeAll { $0.kind == item.kind && $0.account == item.account }
            document.items.append(StoredItem(item))
            return true
        }
    }

    public func updateData(_ data: Data, kind: SecretKind, account: String, requireOAuth: Bool) throws -> Bool {
        try modify(creatingStore: false) { document in
            guard let index = document.items.firstIndex(where: { $0.kind == kind && $0.account == account }),
                  !requireOAuth || document.items[index].attributes.isOAuth else {
                return false
            }
            document.items[index].data = data
            return true
        }
    }

    public func delete(_ kind: SecretKind, account: String) throws -> Bool {
        try modify(creatingStore: false) { document in
            let before = document.items.count
            document.items.removeAll { $0.kind == kind && $0.account == account }
            return document.items.count != before
        }
    }

    public func list(_ kind: SecretKind) throws -> [SecretEntry] {
        try load().items.filter { $0.kind == kind }.map { $0.item.entry }
    }

    // MARK: - Document

    private struct StoredItem: Codable {
        var kind: SecretKind
        var account: String
        var attributes: SecretAttributes
        var data: Data

        init(_ item: SecretItem) {
            kind = item.kind
            account = item.account
            attributes = item.attributes
            data = item.data
        }

        var item: SecretItem {
            SecretItem(kind: kind, account: account, attributes: attributes, data: data)
        }
    }

    private struct Document: Codable {
        var version = 1
        var items: [StoredItem] = []
    }

    /// The current contents; empty if nothing was stored yet. Creates nothing.
    private func load() throws -> Document {
        guard try checkDirectory(create: false) else { return Document() }
        guard let sealed = try readFileIfPresent(storeURL, maxMode: 0o600) else { return Document() }
        guard let key = try loadKey(create: false) else {
            throw SecretStoreError.missingKey(storePath: storeURL.path, keyPath: keySourceDescription)
        }
        return try unseal(sealed, with: key)
    }

    /// Runs `change` on the current contents under the store's locks and writes the
    /// document back if `change` returns true. Without `creatingStore`, a missing
    /// store is left missing (and no folder or key is created).
    @discardableResult
    private func modify(creatingStore: Bool, _ change: (inout Document) throws -> Bool) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard try checkDirectory(create: creatingStore) else { return false }
        let lockFD = try openLockFile()
        defer { close(lockFD) }
        guard flock(lockFD, LOCK_EX) == 0 else {
            throw SecretStoreError.io(path: lockURL.path, operation: "lock", errno: errno)
        }
        defer { flock(lockFD, LOCK_UN) }

        let sealed = try readFileIfPresent(storeURL, maxMode: 0o600)
        if sealed == nil && !creatingStore {
            return false
        }
        let key: SymmetricKey
        if sealed != nil {
            guard let existing = try loadKey(create: false) else {
                throw SecretStoreError.missingKey(storePath: storeURL.path, keyPath: keySourceDescription)
            }
            key = existing
        } else {
            key = try loadKey(create: true)!
        }

        var document = try sealed.map { try unseal($0, with: key) } ?? Document()
        guard try change(&document) else { return false }
        try writeAtomically(try seal(document, with: key), to: storeURL)
        return true
    }

    private func seal(_ document: Document, with key: SymmetricKey) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(document)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: Self.magic)
        guard let combined = box.combined else {
            throw SecretStoreError.corruptStore(path: storeURL.path)
        }
        return Self.magic + combined
    }

    private func unseal(_ sealed: Data, with key: SymmetricKey) throws -> Document {
        guard sealed.count > Self.magic.count, sealed.prefix(Self.magic.count) == Self.magic else {
            throw SecretStoreError.corruptStore(path: storeURL.path)
        }
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: sealed.dropFirst(Self.magic.count))
            plaintext = try AES.GCM.open(box, using: key, authenticating: Self.magic)
        } catch {
            throw SecretStoreError.cannotDecrypt(path: storeURL.path)
        }
        do {
            return try JSONDecoder().decode(Document.self, from: plaintext)
        } catch {
            throw SecretStoreError.corruptStore(path: storeURL.path)
        }
    }

    // MARK: - Key

    private var credentialKeyURL: URL? {
        credentialsDirectory?.appendingPathComponent(Self.credentialName)
    }

    private var keySourceDescription: String {
        if let url = credentialKeyURL, FileManager.default.fileExists(atPath: url.path) {
            return url.path
        }
        return keyFileURL.path
    }

    /// The key from systemd's credentials if present, else from `secret.key`, which is
    /// created with a new random key if `create` is set and it does not exist.
    private func loadKey(create: Bool) throws -> SymmetricKey? {
        if let url = credentialKeyURL, let data = try readFileIfPresent(url, maxMode: 0o770, requireOwner: false) {
            return SymmetricKey(data: try Self.parseKey(data, path: url.path))
        }
        if let data = try readFileIfPresent(keyFileURL, maxMode: 0o600) {
            return SymmetricKey(data: try Self.parseKey(data, path: keyFileURL.path))
        }
        guard create else { return nil }

        let key = SymmetricKey(size: .bits256)
        let encoded = key.withUnsafeBytes { Data($0).base64EncodedString() } + "\n"
        let fd = posixOpen(keyFileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd < 0 {
            if errno == EEXIST, let data = try readFileIfPresent(keyFileURL, maxMode: 0o600) {
                // Another process created it first.
                return SymmetricKey(data: try Self.parseKey(data, path: keyFileURL.path))
            }
            throw SecretStoreError.io(path: keyFileURL.path, operation: "create", errno: errno)
        }
        do {
            defer { close(fd) }
            fchmod(fd, 0o600)
            try Self.writeAll(Data(encoded.utf8), to: fd, path: keyFileURL.path)
            // The key must be durable before any store sealed with it is: a store
            // that survives a crash without its key can never be read again.
            guard fsync(fd) == 0 else {
                throw SecretStoreError.io(path: keyFileURL.path, operation: "sync", errno: errno)
            }
        } catch {
            unlink(keyFileURL.path)
            throw error
        }
        syncDirectory()
        return key
    }

    /// The 32 key bytes from the raw bytes, or from base64 or hex text of them.
    static func parseKey(_ data: Data, path: String) throws -> Data {
        if data.count == 32 {
            return data
        }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if let decoded = Data(base64Encoded: text), decoded.count == 32 {
            return decoded
        }
        if text.count == 64 {
            var bytes: [UInt8] = []
            var index = text.startIndex
            while index < text.endIndex {
                let next = text.index(index, offsetBy: 2)
                guard let byte = UInt8(text[index..<next], radix: 16) else { break }
                bytes.append(byte)
                index = next
            }
            if bytes.count == 32 {
                return Data(bytes)
            }
        }
        throw SecretStoreError.invalidKey(path: path)
    }

    // MARK: - Files and permissions

    /// Checks the folder; returns false if it doesn't exist and `create` is false.
    private func checkDirectory(create: Bool) throws -> Bool {
        let path = directory.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else {
                throw SecretStoreError.io(path: path, operation: "inspect", errno: errno)
            }
            guard create else { return false }
            let parent = directory.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if mkdir(path, 0o700) != 0 && errno != EEXIST {
                throw SecretStoreError.io(path: path, operation: "create", errno: errno)
            }
            chmod(path, 0o700)  // in case the umask took away owner bits
            guard lstat(path, &info) == 0 else {
                throw SecretStoreError.io(path: path, operation: "inspect", errno: errno)
            }
        }
        guard UInt32(info.st_mode) & 0o170000 == 0o040000 else {
            throw SecretStoreError.unexpectedFileType(path: path)
        }
        try Self.checkOwnerAndMode(info, path: path, maxMode: 0o700, fix: "chmod 700 \(path)")
        return true
    }

    /// Reads a file if it exists, after checking it is a regular file of this user
    /// that grants nothing beyond `maxMode`.
    private func readFileIfPresent(_ url: URL, maxMode: UInt32, requireOwner: Bool = true) throws -> Data? {
        let path = url.path
        let fd = posixOpen(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw SecretStoreError.unexpectedFileType(path: path) }
            throw SecretStoreError.io(path: path, operation: "open", errno: errno)
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw SecretStoreError.io(path: path, operation: "inspect", errno: errno)
        }
        guard UInt32(info.st_mode) & 0o170000 == 0o100000 else {
            throw SecretStoreError.unexpectedFileType(path: path)
        }
        if requireOwner {
            try Self.checkOwnerAndMode(info, path: path, maxMode: maxMode, fix: "chmod 600 \(path)")
        } else if UInt32(info.st_mode) & ~maxMode & 0o777 != 0 {
            throw SecretStoreError.insecurePermissions(path: path, mode: UInt32(info.st_mode), fix: "chmod o-rwx \(path)")
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { posixRead(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw SecretStoreError.io(path: path, operation: "read", errno: errno)
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
        }
        return data
    }

    private static func checkOwnerAndMode(_ info: stat, path: String, maxMode: UInt32, fix: String) throws {
        let uid = geteuid()
        guard info.st_uid == uid else {
            throw SecretStoreError.wrongOwner(path: path, owner: UInt32(info.st_uid), expected: UInt32(uid))
        }
        guard UInt32(info.st_mode) & ~maxMode & 0o777 == 0 else {
            throw SecretStoreError.insecurePermissions(path: path, mode: UInt32(info.st_mode), fix: fix)
        }
    }

    private func openLockFile() throws -> Int32 {
        let fd = posixOpen(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw SecretStoreError.io(path: lockURL.path, operation: "open", errno: errno)
        }
        return fd
    }

    /// Writes `data` to a new temporary file in the folder and renames it over `url`.
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let temporaryPath = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = posixOpen(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw SecretStoreError.io(path: temporaryPath, operation: "create", errno: errno)
        }
        do {
            defer { close(fd) }
            fchmod(fd, 0o600)
            try Self.writeAll(data, to: fd, path: temporaryPath)
            guard fsync(fd) == 0 else {
                throw SecretStoreError.io(path: temporaryPath, operation: "sync", errno: errno)
            }
        } catch {
            unlink(temporaryPath)
            throw error
        }
        guard rename(temporaryPath, url.path) == 0 else {
            let code = errno
            unlink(temporaryPath)
            throw SecretStoreError.io(path: url.path, operation: "replace", errno: code)
        }
        syncDirectory()
    }

    private static func writeAll(_ data: Data, to fd: Int32, path: String) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = posixWrite(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SecretStoreError.io(path: path, operation: "write", errno: errno)
                }
                offset += written
            }
        }
    }

    /// Makes a rename durable; best effort.
    private func syncDirectory() {
        let fd = posixOpen(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        fsync(fd)
        close(fd)
    }
}

// File-scope wrappers: inside FileSecretStore, `open`, `read` and `write` would
// resolve to its own methods.
private func posixOpen(_ path: String, _ flags: Int32, _ mode: mode_t = 0) -> Int32 {
    open(path, flags, mode)
}

private func posixRead(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(fd, buffer, count)
}

private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}
