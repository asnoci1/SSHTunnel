import Foundation
import CryptoKit

struct SavedConnection: Decodable, Equatable {
    let tunnel: Tunnel
    let password: String
}

private struct EncryptedConnection: Codable {
    let tunnel: Tunnel
    let encryptedPassword: Data

    private static func context(_ tunnel: Tunnel) throws -> Data {
        try JSONEncoder().encode([tunnel.id.uuidString, tunnel.host, tunnel.user, tunnel.sshPort])
    }

    init(_ entry: SavedConnection, key: SymmetricKey) throws {
        tunnel = entry.tunnel
        let sealed = try AES.GCM.seal(Data(entry.password.utf8), using: key,
                                      authenticating: Self.context(entry.tunnel))
        guard let combined = sealed.combined else { throw CryptoKitError.incorrectParameterSize }
        encryptedPassword = combined
    }

    func decrypt(using key: SymmetricKey) throws -> SavedConnection {
        let box = try AES.GCM.SealedBox(combined: encryptedPassword)
        let data = try AES.GCM.open(box, using: key, authenticating: Self.context(tunnel))
        guard let password = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        return SavedConnection(tunnel: tunnel, password: password)
    }
}

struct ProjectStore {
    static let applicationSupport = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SSHTunnel", isDirectory: true)

    let directory: URL

    init(directory: URL = ProjectStore.applicationSupport) {
        self.directory = directory
    }

    private var file: URL { directory.appendingPathComponent("connections.json") }

    private func encryptionKey(create: Bool) throws -> SymmetricKey {
        let url = directory.appendingPathComponent("password.key")
        let manager = FileManager.default
        if create && !manager.fileExists(atPath: url.path) {
            let key = SymmetricKey(size: .bits256)
            let temporary = directory.appendingPathComponent(UUID().uuidString)
            defer { try? manager.removeItem(at: temporary) }
            try key.withUnsafeBytes { try Data($0).write(to: temporary, options: .withoutOverwriting) }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            if link(temporary.path, url.path) != 0 && errno != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let data = try Data(contentsOf: url)
        guard data.count == 32 else { throw CryptoKitError.incorrectKeySize }
        return SymmetricKey(data: data)
    }

    private func readFile() throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func decode(_ data: Data) throws -> (entries: [SavedConnection], legacy: Bool) {
        let decoder = JSONDecoder()
        if let encrypted = try? decoder.decode([EncryptedConnection].self, from: data) {
            if encrypted.isEmpty { return ([], false) }
            let key = try encryptionKey(create: false)
            return (try encrypted.map { try $0.decrypt(using: key) }, false)
        }
        return (try decoder.decode([SavedConnection].self, from: data), true)
    }

    func load() throws -> [SavedConnection]? {
        guard let data = try readFile() else { return nil }
        let result = try decode(data)
        if result.legacy {
            try write(result.entries, replacing: result.entries)
        }
        return result.entries
    }

    func write(_ entries: [SavedConnection], replacing previous: [SavedConnection]?) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        defer { close(fd) }
        guard fchmod(fd, 0o700) == 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(.EBUSY)
        }
        guard try readFile().map({ try decode($0).entries }) == previous else {
            throw NSError(domain: "SSHTunnel", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "配置已在其他窗口更新，请重新打开应用。"])
        }
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        let key = try encryptionKey(create: true)
        let encrypted = try entries.map { try EncryptedConnection($0, key: key) }
        let data = try JSONEncoder().encode(encrypted)
        try data.write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard try decode(Data(contentsOf: temporary)).entries == entries else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
