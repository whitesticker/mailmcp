import CommonCrypto
import Foundation

struct DeviceConfig: Codable, Sendable {
    var vaultPath: String
    var lastWrittenGeneration: Int
    var lastWrittenHash: String
}

struct VaultDescriptor: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var localPath: String
    var syncPath: String?
    var lastSyncedHash: String
    var lastSyncAt: Date?
    var lastSyncStatus: String

    var localURL: URL { URL(fileURLWithPath: localPath) }

    var replicaURL: URL? {
        guard let syncPath, !syncPath.isEmpty else { return nil }
        return URL(fileURLWithPath: syncPath, isDirectory: true).appendingPathComponent("MailMCP.vault")
    }

    /// Encrypted per-device state folder (`<syncFolder>/state/`) beside `MailMCP.vault`.
    var stateDirectoryURL: URL? {
        guard let syncPath, !syncPath.isEmpty else { return nil }
        return URL(fileURLWithPath: syncPath, isDirectory: true).appendingPathComponent("state", isDirectory: true)
    }

    /// Friendly location shown on the Unlock screen and Vault list (prefers synced iCloud folder over internal local mirror).
    var displayPath: String {
        if let syncPath, !syncPath.isEmpty {
            return Paths.friendlyDisplayPath(syncPath)
        }
        return Paths.friendlyDisplayPath(localPath)
    }
}

struct VaultRegistry: Codable, Sendable {
    var vaults: [VaultDescriptor]
    var activeID: UUID?
    var mcpExposure: MCPExposure
    var keepRunningOnCommandQ: Bool
    var hideDockIconWhenClosed: Bool
    var persistToolHistory: Bool
    var toolHistoryLimit: Int
    /// Obsidian-style top-level sync root folder (defaults to `iCloud Drive/MailMCP` when nil).
    var cloudSyncRootPath: String?
    /// Stable per-Mac identifier so each device writes its own `state/device-<id>.enc` without conflicts.
    var deviceID: String

    static let empty = VaultRegistry(
        vaults: [],
        activeID: nil,
        mcpExposure: .activeOnly,
        keepRunningOnCommandQ: true
    )

    enum CodingKeys: String, CodingKey {
        case vaults, activeID, mcpExposure, keepRunningOnCommandQ, hideDockIconWhenClosed, persistToolHistory, toolHistoryLimit
        case cloudSyncRootPath, deviceID
    }

    init(
        vaults: [VaultDescriptor],
        activeID: UUID?,
        mcpExposure: MCPExposure,
        keepRunningOnCommandQ: Bool = true,
        hideDockIconWhenClosed: Bool = false,
        persistToolHistory: Bool = false,
        toolHistoryLimit: Int = MCPCallLog.defaultHistoryLimit,
        cloudSyncRootPath: String? = nil,
        deviceID: String = UUID().uuidString
    ) {
        self.vaults = vaults
        self.activeID = activeID
        self.mcpExposure = mcpExposure
        self.keepRunningOnCommandQ = keepRunningOnCommandQ
        self.hideDockIconWhenClosed = hideDockIconWhenClosed
        self.persistToolHistory = persistToolHistory
        self.toolHistoryLimit = MCPCallLog.clampedLimit(toolHistoryLimit)
        self.cloudSyncRootPath = cloudSyncRootPath
        self.deviceID = deviceID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        vaults = try container.decode([VaultDescriptor].self, forKey: .vaults)
        activeID = try container.decodeIfPresent(UUID.self, forKey: .activeID)
        mcpExposure = try container.decodeIfPresent(MCPExposure.self, forKey: .mcpExposure) ?? .activeOnly
        keepRunningOnCommandQ = try container.decodeIfPresent(Bool.self, forKey: .keepRunningOnCommandQ) ?? true
        hideDockIconWhenClosed = try container.decodeIfPresent(Bool.self, forKey: .hideDockIconWhenClosed) ?? false
        persistToolHistory = try container.decodeIfPresent(Bool.self, forKey: .persistToolHistory) ?? false
        toolHistoryLimit = MCPCallLog.clampedLimit(
            try container.decodeIfPresent(Int.self, forKey: .toolHistoryLimit) ?? MCPCallLog.defaultHistoryLimit
        )
        cloudSyncRootPath = try container.decodeIfPresent(String.self, forKey: .cloudSyncRootPath)
        deviceID = try container.decodeIfPresent(String.self, forKey: .deviceID) ?? UUID().uuidString
    }

    var active: VaultDescriptor? {
        if let activeID, let match = vaults.first(where: { $0.id == activeID }) {
            return match
        }
        return vaults.first
    }

    mutating func upsert(_ descriptor: VaultDescriptor) {
        if let index = vaults.firstIndex(where: { $0.id == descriptor.id }) {
            vaults[index] = descriptor
        } else {
            vaults.append(descriptor)
        }
        if activeID == nil {
            activeID = descriptor.id
        }
    }

    mutating func replaceID(_ oldID: UUID, with newID: UUID) {
        if let index = vaults.firstIndex(where: { $0.id == oldID }) {
            vaults[index].id = newID
        }
        if activeID == oldID {
            activeID = newID
        }
    }

    func descriptor(id: UUID) -> VaultDescriptor? {
        vaults.first(where: { $0.id == id })
    }
}

enum VaultRegistryStore {
    static var url: URL {
        Paths.applicationSupport.appendingPathComponent("device-config.json")
    }

    static func load() -> VaultRegistry {
        if let data = try? Data(contentsOf: url) {
            if let registry = decodeRegistry(data) {
                return registry
            }
            if let legacy = try? JSONCoders.decoder.decode(DeviceConfig.self, from: data) {
                let migrated = migrateLegacy(legacy)
                try? save(migrated)
                return migrated
            }
        }
        let bootstrapped = bootstrapFromDefaultFile()
        if !bootstrapped.vaults.isEmpty {
            try? save(bootstrapped)
        }
        return bootstrapped
    }

    static func save(_ registry: VaultRegistry) throws {
        try FileManager.default.createDirectory(at: Paths.applicationSupport, withIntermediateDirectories: true)
        try JSONCoders.encoder.encode(registry).write(to: url, options: .atomic)
    }

    static func decodeRegistry(_ data: Data) -> VaultRegistry? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["vaults"] != nil else {
            return nil
        }
        return try? JSONCoders.decoder.decode(VaultRegistry.self, from: data)
    }

    static func migrateLegacy(_ config: DeviceConfig) -> VaultRegistry {
        let id = UUID()
        let localPath = config.vaultPath
        let syncPath: String?
        if config.vaultPath == Paths.defaultVaultURL.path
            || config.vaultPath.hasPrefix(Paths.applicationSupport.path) {
            syncPath = nil
        } else {
            syncPath = URL(fileURLWithPath: config.vaultPath).deletingLastPathComponent().path
        }
        let descriptor = VaultDescriptor(
            id: id,
            name: "Personal",
            localPath: localPath,
            syncPath: syncPath,
            lastSyncedHash: config.lastWrittenHash,
            lastSyncAt: nil,
            lastSyncStatus: "Migrated from a single-vault setup."
        )
        return VaultRegistry(vaults: [descriptor], activeID: id, mcpExposure: .activeOnly, keepRunningOnCommandQ: true)
    }

    static func bootstrapFromDefaultFile() -> VaultRegistry {
        let url = Paths.defaultVaultURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .empty
        }
        let id = UUID()
        let descriptor = VaultDescriptor(
            id: id,
            name: "Personal",
            localPath: url.path,
            syncPath: nil,
            lastSyncedHash: "",
            lastSyncAt: nil,
            lastSyncStatus: ""
        )
        return VaultRegistry(vaults: [descriptor], activeID: id, mcpExposure: .activeOnly, keepRunningOnCommandQ: true)
    }
}

enum DeviceConfigStore {
    static var url: URL { VaultRegistryStore.url }

    static func load() -> DeviceConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONCoders.decoder.decode(DeviceConfig.self, from: data)
    }

    static func save(_ config: DeviceConfig) throws {
        try VaultRegistryStore.save(VaultRegistryStore.migrateLegacy(config))
    }
}

enum Paths {
    static var applicationSupport: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MailMCP", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var defaultVaultURL: URL {
        applicationSupport.appendingPathComponent("MailMCP.vault")
    }

    static var pendingSendsURL: URL {
        applicationSupport.appendingPathComponent("pending-sends.json")
    }

    static var mcpSocket: URL {
        applicationSupport.appendingPathComponent("mcp.sock")
    }

    static var pendingIMAPImportURL: URL {
        applicationSupport.appendingPathComponent("pending-imap-import-path")
    }

    static var toolHistoryURL: URL {
        applicationSupport.appendingPathComponent("tool-history.json")
    }

    static var mailboxCacheDirectory: URL {
        applicationSupport.appendingPathComponent("cache", isDirectory: true)
    }

    static var removedMailDirectory: URL {
        applicationSupport.appendingPathComponent("removed-mail.noindex", isDirectory: true)
    }

    static var orderAICacheURL: URL {
        applicationSupport.appendingPathComponent("order-ai-cache.json")
    }

    static var orderListCacheURL: URL {
        applicationSupport.appendingPathComponent("order-list-cache.json")
    }

    static var orderOverridesURL: URL {
        applicationSupport.appendingPathComponent("order-overrides.json")
    }

    static var orderFeedbackURL: URL {
        applicationSupport.appendingPathComponent("order-feedback.json")
    }

    static var orderIntelligenceSettingsURL: URL {
        applicationSupport.appendingPathComponent("order-intelligence-settings.json")
    }

    static var accountDirectoryOverridesURL: URL {
        applicationSupport.appendingPathComponent("account-directory-overrides.json")
    }

    /// Default Obsidian-style top-level app folder in iCloud Drive (`iCloud Drive/MailMCP/`).
    static var defaultICloudRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
            .appendingPathComponent("MailMCP", isDirectory: true)
    }

    static var isICloudDriveAvailable: Bool {
        let cloudDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: cloudDocs.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func effectiveCloudRootURL(customPath: String?) -> URL {
        if let customPath, !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        return defaultICloudRootURL
    }

    static func sanitizedFolderName(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let parts = raw.components(separatedBy: forbidden).joined(separator: "-")
        let trimmed = parts.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".")))
        return trimmed.isEmpty ? "Personal" : trimmed
    }

    /// One subfolder per vault inside the top-level cloud root (e.g. `iCloud Drive/MailMCP/Personal/`).
    static func defaultVaultSyncFolder(vaultName: String, customRootPath: String? = nil) -> URL {
        effectiveCloudRootURL(customPath: customRootPath)
            .appendingPathComponent(sanitizedFolderName(vaultName), isDirectory: true)
    }

    static func friendlyDisplayPath(_ path: String) -> String {
        let cloudDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs").path
        if path == cloudDocs {
            return "iCloud Drive"
        }
        if path.hasPrefix(cloudDocs + "/") {
            return "iCloud Drive/" + String(path.dropFirst(cloudDocs.count + 1))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home + "/") {
            return "~/" + String(path.dropFirst(home.count + 1))
        }
        return path
    }

    static func localVaultURL(id: UUID) -> URL {
        applicationSupport
            .appendingPathComponent("vaults", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
            .appendingPathComponent("MailMCP.vault")
    }

    static func vaultURL(syncFolder: String?) -> URL {
        if let syncFolder, !syncFolder.isEmpty {
            return URL(fileURLWithPath: syncFolder, isDirectory: true)
                .appendingPathComponent("MailMCP.vault")
        }
        if let active = VaultRegistryStore.load().active {
            return active.localURL
        }
        return defaultVaultURL
    }
}

enum FileHash {
    static func sha256Hex(_ data: Data) -> String {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buf in
            _ = CC_SHA256(buf.baseAddress, CC_LONG(data.count), &hash)
        }
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(fileAt url: URL) throws -> String {
        sha256Hex(try Data(contentsOf: url))
    }
}
