import CryptoKit
import Foundation

/// Message files on disk, one `.eml` per stored message content.
///
/// Layout: `<root>/<account UUID>/<2-hex shard>/<sha256(content key)>.eml`. The root folder ends in `.noindex`
/// so Spotlight skips it. Every read and write goes through `read`/`write`, which is where encryption would go.
final class EMLStore: @unchecked Sendable {
    let root: URL
    private let fileManager = FileManager.default

    init(root: URL) {
        self.root = root
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent(".metadata_never_index")
        if !fileManager.fileExists(atPath: marker.path) {
            fileManager.createFile(atPath: marker.path, contents: Data())
        }
    }

    static func relativePath(accountID: UUID, contentKey: String) -> String {
        let digest = SHA256.hash(data: Data(contentKey.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(accountID.uuidString)/\(digest.prefix(2))/\(digest).eml"
    }

    /// Writes atomically and returns the relative path and byte count.
    @discardableResult
    func write(_ data: Data, accountID: UUID, contentKey: String) throws -> (path: String, bytes: Int) {
        let relative = Self.relativePath(accountID: accountID, contentKey: contentKey)
        let url = root.appendingPathComponent(relative)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return (relative, data.count)
    }

    func read(_ relativePath: String) -> Data? {
        guard !relativePath.isEmpty else { return nil }
        return try? Data(contentsOf: root.appendingPathComponent(relativePath))
    }

    /// Reads only the leading bytes of a stored `.eml` (for fast header inspection without loading large attachments).
    func readPrefix(_ relativePath: String, maxBytes: Int = 65_536) -> Data? {
        guard !relativePath.isEmpty, maxBytes > 0 else { return nil }
        let url = root.appendingPathComponent(relativePath)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytes)
    }

    func delete(_ relativePath: String) {
        guard !relativePath.isEmpty else { return }
        try? fileManager.removeItem(at: root.appendingPathComponent(relativePath))
    }

    /// Moves a file to the same relative path under another store's root.
    @discardableResult
    func move(_ relativePath: String, to other: EMLStore) -> Bool {
        guard !relativePath.isEmpty else { return false }
        let source = root.appendingPathComponent(relativePath)
        let target = other.root.appendingPathComponent(relativePath)
        do {
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
            try fileManager.moveItem(at: source, to: target)
            return true
        } catch {
            return false
        }
    }

    /// Every stored file as (account, relative path), for rebuilding an index from the files alone.
    func allFiles(accountID: UUID? = nil) -> [(accountID: UUID, path: String)] {
        let accounts: [URL]
        if let accountID {
            accounts = [root.appendingPathComponent(accountID.uuidString)]
        } else {
            accounts = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        }
        var files: [(UUID, String)] = []
        for accountURL in accounts {
            guard let id = UUID(uuidString: accountURL.lastPathComponent),
                  let enumerator = fileManager.enumerator(at: accountURL, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "eml" {
                let parent = url.deletingLastPathComponent().lastPathComponent
                files.append((id, "\(id.uuidString)/\(parent)/\(url.lastPathComponent)"))
            }
        }
        return files
    }

    func deleteAccount(_ accountID: UUID) {
        try? fileManager.removeItem(at: root.appendingPathComponent(accountID.uuidString))
    }

    func deleteAll() {
        guard let children = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for child in children where child.lastPathComponent != ".metadata_never_index" {
            try? fileManager.removeItem(at: child)
        }
    }

    /// Bytes on disk under one account (or all accounts), measured from the file system.
    func diskBytes(accountID: UUID? = nil) -> Int64 {
        let base = accountID.map { root.appendingPathComponent($0.uuidString) } ?? root
        guard let enumerator = fileManager.enumerator(
            at: base,
            includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }
}
