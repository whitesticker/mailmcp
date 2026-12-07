import Foundation

enum MailProviderKind: String, Codable, CaseIterable, Identifiable {
    case gmail
    case outlook
    case imap

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gmail: return "Gmail"
        case .outlook: return "Outlook / Microsoft 365"
        case .imap: return "IMAP / SMTP"
        }
    }
}

enum SafetyMode: String, Codable, CaseIterable, Identifiable {
    case readOnly
    case drafts
    case send

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readOnly: return "Read only"
        case .drafts: return "Read + drafts + organize"
        case .send: return "Read + drafts + send"
        }
    }

    var allowsOrganize: Bool { self != .readOnly }
    var allowsDrafts: Bool { self != .readOnly }
    var allowsSend: Bool { self == .send }
}

/// How much of each message a stored `.eml` holds. Ordered: a higher level contains everything a lower one does.
enum EMLLevel: Int, Codable, Comparable, Sendable {
    /// The complete header block, no body.
    case headers = 1
    /// Headers plus text and HTML parts; attachment parts are empty placeholders that record name, type and size.
    case text = 2
    /// The message exactly as the server sent it.
    case full = 3

    static func < (lhs: EMLLevel, rhs: EMLLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Every mailbox mirrors the whole account; the scope decides how much of each message is stored (docs/sync-retention.md).
enum AccountSyncScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case headers
    case noAttachments
    case everything

    var id: String { rawValue }

    var title: String {
        switch self {
        case .headers: return "Headers only"
        case .noAttachments: return "Everything except attachments"
        case .everything: return "Everything"
        }
    }

    var level: EMLLevel {
        switch self {
        case .headers: return .headers
        case .noAttachments: return .text
        case .everything: return .full
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // Values from before v3 (off, recent, days) fall back to the default; MailAccount's v3 migration resets "everything" too.
        self = AccountSyncScope(rawValue: raw) ?? MailAccount.defaultSyncScope
    }
}

enum AccountSyncSchedule: String, Codable, CaseIterable, Identifiable, Sendable {
    case manual
    case every15Minutes
    case every30Minutes
    case hourly
    case every6Hours
    case daily

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: return "Manual only"
        case .every15Minutes: return "Every 15 minutes"
        case .every30Minutes: return "Every 30 minutes"
        case .hourly: return "Every hour"
        case .every6Hours: return "Every 6 hours"
        case .daily: return "Daily"
        }
    }

    var interval: TimeInterval? {
        switch self {
        case .manual: return nil
        case .every15Minutes: return 15 * 60
        case .every30Minutes: return 30 * 60
        case .hourly: return 3_600
        case .every6Hours: return 6 * 3_600
        case .daily: return 86_400
        }
    }
}

struct CacheSyncPolicy: Codable, Hashable, Sendable {
    /// The cache is always on in the app; `false` is only used by tests to exercise the no-cache path.
    var enabled: Bool
    /// The mailbox's scope once `effective(for:)` has resolved it; the global value is only a fallback.
    var scope: AccountSyncScope
    var cooldownSeconds: Int
    var dailyBandwidthCapMB: Int
    var pauseAutoSyncOnBattery: Bool
    /// Keep the stored copy of a message once the server no longer has it in any synced folder.
    var keepRemovedMail: Bool

    static let `default` = CacheSyncPolicy()

    init(
        enabled: Bool = true,
        scope: AccountSyncScope = MailAccount.defaultSyncScope,
        cooldownSeconds: Int = 60,
        dailyBandwidthCapMB: Int = 1500,
        pauseAutoSyncOnBattery: Bool = true,
        keepRemovedMail: Bool = false
    ) {
        self.enabled = enabled
        self.scope = scope
        self.cooldownSeconds = cooldownSeconds
        self.dailyBandwidthCapMB = dailyBandwidthCapMB
        self.pauseAutoSyncOnBattery = pauseAutoSyncOnBattery
        self.keepRemovedMail = keepRemovedMail
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = true
        scope = try container.decodeIfPresent(AccountSyncScope.self, forKey: .scope) ?? MailAccount.defaultSyncScope
        cooldownSeconds = try container.decodeIfPresent(Int.self, forKey: .cooldownSeconds) ?? 60
        dailyBandwidthCapMB = try container.decodeIfPresent(Int.self, forKey: .dailyBandwidthCapMB) ?? 1500
        pauseAutoSyncOnBattery = try container.decodeIfPresent(Bool.self, forKey: .pauseAutoSyncOnBattery) ?? true
        keepRemovedMail = try container.decodeIfPresent(Bool.self, forKey: .keepRemovedMail) ?? false
    }

    var cacheActive: Bool { enabled }

    var dailyBandwidthCapBytes: Int64 {
        Int64(max(dailyBandwidthCapMB, 100)) * 1_048_576
    }

    func effective(for account: MailAccount) -> CacheSyncPolicy {
        var resolved = self
        resolved.scope = account.syncScope
        return resolved
    }
}

struct OAuthTokens: Codable, Hashable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var scopes: [String]
    var tokenEndpoint: String
    var clientID: String
    var clientSecret: String?

    var isAccessTokenExpired: Bool {
        guard let expiresAt else { return true }
        return expiresAt.timeIntervalSinceNow < 60
    }
}

struct IMAPSettings: Codable, Hashable, Sendable {
    var imapHost: String
    var imapPort: Int
    var imapStartTLS: Bool
    var smtpHost: String
    var smtpPort: Int
    var smtpStartTLS: Bool
    var username: String
    var password: String

    func resolvingBlankHosts(for email: String) throws -> IMAPSettings {
        var resolved = self
        let domain = email.split(separator: "@").last.map(String.init)?.lowercased() ?? ""
        guard !domain.isEmpty else {
            throw MailMCPError.invalidInput("Enter a valid email address.")
        }

        let known: [String: (imap: String, smtp: String, smtpPort: Int, smtpStartTLS: Bool)] = [
            "gmail.com": ("imap.gmail.com", "smtp.gmail.com", 465, false),
            "googlemail.com": ("imap.gmail.com", "smtp.gmail.com", 465, false),
            "icloud.com": ("imap.mail.me.com", "smtp.mail.me.com", 587, true),
            "me.com": ("imap.mail.me.com", "smtp.mail.me.com", 587, true),
            "mac.com": ("imap.mail.me.com", "smtp.mail.me.com", 587, true),
            "fastmail.com": ("imap.fastmail.com", "smtp.fastmail.com", 465, false),
            "yahoo.com": ("imap.mail.yahoo.com", "smtp.mail.yahoo.com", 465, false),
            "outlook.com": ("outlook.office365.com", "smtp.office365.com", 587, true),
            "hotmail.com": ("outlook.office365.com", "smtp.office365.com", 587, true),
            "live.com": ("outlook.office365.com", "smtp.office365.com", 587, true)
        ]
        let defaults = known[domain] ?? ("imap.\(domain)", "smtp.\(domain)", 465, false)

        if resolved.imapHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved.imapHost = defaults.imap
        }
        if resolved.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolved.smtpHost = defaults.smtp
            resolved.smtpPort = defaults.smtpPort
            resolved.smtpStartTLS = defaults.smtpStartTLS
        }
        guard (1...65535).contains(resolved.imapPort),
              (1...65535).contains(resolved.smtpPort) else {
            throw MailMCPError.invalidInput("Ports must be between 1 and 65535.")
        }
        return resolved
    }
}

struct MailAccount: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var provider: MailProviderKind
    var email: String
    var displayName: String
    var oauth: OAuthTokens?
    var imap: IMAPSettings?
    var lastError: String?
    var createdAt: Date
    var syncScope: AccountSyncScope
    var syncSchedule: AccountSyncSchedule
    /// Lowercased sender addresses whose remote images load without asking.
    var trustedImageSenders: [String]
    /// Bumped when default sync policy changes so older accounts can be migrated once (see docs/sync-retention.md).
    var syncPolicyVersion: Int

    /// 4: the option lives under `syncOption`; `syncScope` holds a value 1.6 can still decode.
    static let currentSyncPolicyVersion = 4
    static let defaultSyncScope: AccountSyncScope = .headers
    static let defaultSyncSchedule: AccountSyncSchedule = .every30Minutes

    init(
        id: UUID = UUID(),
        provider: MailProviderKind,
        email: String,
        displayName: String = "",
        oauth: OAuthTokens? = nil,
        imap: IMAPSettings? = nil,
        lastError: String? = nil,
        createdAt: Date = Date(),
        syncScope: AccountSyncScope = MailAccount.defaultSyncScope,
        syncSchedule: AccountSyncSchedule = MailAccount.defaultSyncSchedule,
        trustedImageSenders: [String] = []
    ) {
        self.id = id
        self.provider = provider
        self.email = email
        self.displayName = displayName
        self.oauth = oauth
        self.imap = imap
        self.lastError = lastError
        self.createdAt = createdAt
        self.syncScope = syncScope
        self.syncSchedule = syncSchedule
        self.trustedImageSenders = trustedImageSenders
        self.syncPolicyVersion = Self.currentSyncPolicyVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, provider, email, displayName, oauth, imap, lastError, createdAt
        case syncOption, syncScope, fullSyncBodies, syncSchedule, trustedImageSenders, syncPolicyVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        provider = try container.decode(MailProviderKind.self, forKey: .provider)
        email = try container.decode(String.self, forKey: .email)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        oauth = try container.decodeIfPresent(OAuthTokens.self, forKey: .oauth)
        imap = try container.decodeIfPresent(IMAPSettings.self, forKey: .imap)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        syncSchedule = try container.decodeIfPresent(AccountSyncSchedule.self, forKey: .syncSchedule) ?? Self.defaultSyncSchedule
        trustedImageSenders = try container.decodeIfPresent([String].self, forKey: .trustedImageSenders) ?? []
        let version = try container.decodeIfPresent(Int.self, forKey: .syncPolicyVersion) ?? 1
        let legacyScope = try container.decodeIfPresent(String.self, forKey: .syncScope)
        if version >= 4, let option = try container.decodeIfPresent(AccountSyncScope.self, forKey: .syncOption) {
            syncScope = option
        } else if version == 3, let raw = legacyScope, let scope = AccountSyncScope(rawValue: raw), scope != .everything {
            // Written by a v3 build before `syncOption` existed.
            syncScope = scope
        } else {
            // Before v3, or a vault 1.6 saved again (it drops `syncOption`): every mailbox starts on Headers only.
            syncScope = Self.defaultSyncScope
        }
        if syncSchedule == .manual, version < 2 {
            syncSchedule = Self.defaultSyncSchedule
        }
        syncPolicyVersion = Self.currentSyncPolicyVersion
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(provider, forKey: .provider)
        try container.encode(email, forKey: .email)
        try container.encode(displayName, forKey: .displayName)
        try container.encodeIfPresent(oauth, forKey: .oauth)
        try container.encodeIfPresent(imap, forKey: .imap)
        try container.encodeIfPresent(lastError, forKey: .lastError)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(syncScope, forKey: .syncOption)
        // MailMCP 1.6 only decodes off/recent/days/everything here; its "everything" without bodies is the closest
        // match to Headers only, so the same vault still opens in 1.6.
        try container.encode("everything", forKey: .syncScope)
        try container.encode(syncScope != .headers, forKey: .fullSyncBodies)
        try container.encode(syncSchedule, forKey: .syncSchedule)
        try container.encode(trustedImageSenders, forKey: .trustedImageSenders)
        try container.encode(syncPolicyVersion, forKey: .syncPolicyVersion)
    }
}

struct AppSettings: Codable, Hashable, Sendable {
    var safetyMode: SafetyMode
    var confirmBeforeSend: Bool
    var syncFolderPath: String?
    var googleClientID: String
    var googleClientSecret: String
    var microsoftClientID: String
    var disabledTools: [String]
    var cachePolicy: CacheSyncPolicy

    static let `default` = AppSettings(
        safetyMode: .readOnly,
        confirmBeforeSend: true,
        syncFolderPath: nil,
        googleClientID: "",
        googleClientSecret: "",
        microsoftClientID: "",
        disabledTools: [],
        cachePolicy: .default
    )

    init(
        safetyMode: SafetyMode,
        confirmBeforeSend: Bool,
        syncFolderPath: String?,
        googleClientID: String,
        googleClientSecret: String = "",
        microsoftClientID: String,
        disabledTools: [String] = [],
        cachePolicy: CacheSyncPolicy = .default
    ) {
        self.safetyMode = safetyMode
        self.confirmBeforeSend = confirmBeforeSend
        self.syncFolderPath = syncFolderPath
        self.googleClientID = googleClientID
        self.googleClientSecret = googleClientSecret
        self.microsoftClientID = microsoftClientID
        self.disabledTools = disabledTools
        self.cachePolicy = cachePolicy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        safetyMode = try container.decodeIfPresent(SafetyMode.self, forKey: .safetyMode) ?? .readOnly
        confirmBeforeSend = try container.decodeIfPresent(Bool.self, forKey: .confirmBeforeSend) ?? true
        syncFolderPath = try container.decodeIfPresent(String.self, forKey: .syncFolderPath)
        googleClientID = try container.decodeIfPresent(String.self, forKey: .googleClientID) ?? ""
        googleClientSecret = try container.decodeIfPresent(String.self, forKey: .googleClientSecret) ?? ""
        microsoftClientID = try container.decodeIfPresent(String.self, forKey: .microsoftClientID) ?? ""
        disabledTools = try container.decodeIfPresent([String].self, forKey: .disabledTools) ?? []
        cachePolicy = try container.decodeIfPresent(CacheSyncPolicy.self, forKey: .cachePolicy) ?? .default
    }
}

struct VaultPayload: Codable, Hashable, Sendable {
    static let unsignedID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    var version: Int
    var vaultID: UUID
    var name: String
    var generation: Int
    var accounts: [MailAccount]
    var settings: AppSettings

    static func empty(name: String = "Personal", id: UUID = UUID()) -> VaultPayload {
        VaultPayload(version: 1, vaultID: id, name: name, generation: 1, accounts: [], settings: .default)
    }

    init(
        version: Int,
        vaultID: UUID,
        name: String,
        generation: Int,
        accounts: [MailAccount],
        settings: AppSettings
    ) {
        self.version = version
        self.vaultID = vaultID
        self.name = name
        self.generation = generation
        self.accounts = accounts
        self.settings = settings
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        vaultID = try container.decodeIfPresent(UUID.self, forKey: .vaultID) ?? Self.unsignedID
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Personal"
        generation = try container.decodeIfPresent(Int.self, forKey: .generation) ?? 1
        accounts = try container.decodeIfPresent([MailAccount].self, forKey: .accounts) ?? []
        settings = try container.decodeIfPresent(AppSettings.self, forKey: .settings) ?? .default
    }
}

enum MCPExposure: String, Codable, CaseIterable, Identifiable, Sendable {
    case activeOnly
    case allUnlocked

    var id: String { rawValue }

    var title: String {
        switch self {
        case .activeOnly: return "Active vault only"
        case .allUnlocked: return "All unlocked vaults"
        }
    }
}

struct MailSummary: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var accountID: UUID
    var accountEmail: String
    var threadID: String?
    var from: String
    var to: [String]
    var subject: String
    var date: Date?
    var snippet: String
    var isUnread: Bool
    var labels: [String]
    var mailbox: String?
    var mailboxKind: String?
    /// The Message-ID header, for IMAP threading; nil where the provider has native threads.
    var rfcMessageID: String?
    /// Local MailMCP tags, filled in for agent results; nil when not looked up.
    var tags: [String]?

    var isStarred: Bool {
        labels.contains {
            let lower = $0.lowercased()
            return lower == "starred" || lower == "\\flagged" || lower == "flagged"
        }
    }

    init(
        id: String,
        accountID: UUID,
        accountEmail: String,
        threadID: String? = nil,
        from: String,
        to: [String],
        subject: String,
        date: Date?,
        snippet: String,
        isUnread: Bool,
        labels: [String],
        mailbox: String? = nil,
        mailboxKind: String? = nil,
        rfcMessageID: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.threadID = threadID
        self.rfcMessageID = rfcMessageID
        self.from = from
        self.to = to
        self.subject = subject
        self.date = date
        self.snippet = snippet
        self.isUnread = isUnread
        self.labels = labels
        self.mailbox = mailbox
        self.mailboxKind = mailboxKind
    }
}

struct MailAttachmentMeta: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var filename: String
    var mimeType: String
    var size: Int?
}

struct MailMessage: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var accountID: UUID
    var accountEmail: String
    var threadID: String?
    var from: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var subject: String
    var date: Date?
    var body: String
    var bodyHTML: String?
    var isUnread: Bool
    var labels: [String]
    var attachments: [MailAttachmentMeta]
    var mailbox: String? = nil
    var mailboxKind: String? = nil
    var rfcMessageID: String? = nil
    var tags: [String]? = nil

    var isStarred: Bool {
        labels.contains {
            let lower = $0.lowercased()
            return lower == "starred" || lower == "\\flagged" || lower == "flagged"
        }
    }
}

struct MailFolderCount: Codable, Hashable, Sendable, Identifiable {
    var id: String { remoteID ?? name }
    var name: String
    var messages: Int?
    var unseen: Int?
    var selectable: Bool
    var remoteID: String? = nil
}

struct MailThread: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var accountID: UUID
    var accountEmail: String
    var subject: String
    var participants: [String]
    var snippet: String
    var date: Date?
    var messageCount: Int
    var isUnread: Bool
    var tags: [String]? = nil
}

extension MailThread {
    /// Copies of one message filed in several folders (Gmail labels over IMAP) share sender, date and subject.
    static func copyKey(_ message: MailSummary) -> String {
        "\(message.from)|\(message.date?.timeIntervalSince1970 ?? 0)|\(message.subject)"
    }

    /// Groups listed messages by thread id (subject when there is none), newest thread first. `knownCounts`
    /// supplies fuller per-thread totals than the listing itself, e.g. from the cache.
    static func grouping(
        _ messages: [MailSummary],
        account: MailAccount,
        knownCounts: [String: Int] = [:]
    ) -> [MailThread] {
        var groups: [String: [MailSummary]] = [:]
        var order: [String] = []
        for message in messages {
            let key = message.threadID ?? message.subject.lowercased()
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(message)
        }
        return order.compactMap { key -> MailThread? in
            guard let all = groups[key] else { return nil }
            var seen = Set<String>()
            let items = all.filter { seen.insert(copyKey($0)).inserted }
            guard let newest = items.max(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) else { return nil }
            var participants: [String] = []
            for item in items.sorted(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) })
            where !participants.contains(item.from) {
                participants.append(item.from)
            }
            return MailThread(
                id: key,
                accountID: account.id,
                accountEmail: account.email,
                subject: newest.subject,
                participants: participants,
                snippet: newest.snippet,
                date: newest.date,
                messageCount: max(items.count, knownCounts[key] ?? 0),
                isUnread: items.contains(where: \.isUnread)
            )
        }
        .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }
}

struct MailDraft: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var accountEmail: String
    var to: [String]
    var cc: [String]
    var subject: String
    var snippet: String
    var date: Date?
}

struct MailContact: Codable, Hashable, Sendable, Identifiable {
    var id: String { address }
    var address: String
    var name: String
    var count: Int
}

struct InboxDigest: Codable, Sendable {
    var account: String
    var inboxTotal: Int
    var inboxUnread: Int
    var snoozed: Int
    var needsReply: [MailSummary]
    var agingUnread: [MailSummary]
    var topSenders: [MailContact]
    var note: String
    var freshness: MailboxFreshness?
}

struct MailAttachmentData: Codable, Hashable, Sendable {
    var meta: MailAttachmentMeta
    var dataBase64: String
}

enum MailModifyAction: String, Codable, Sendable {
    case archive
    case trash
    case markRead
    case markUnread
    case star
    case unstar
    case addLabel
    case removeLabel
}

struct PendingSend: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var accountID: UUID
    var accountEmail: String
    var to: [String]
    var cc: [String]
    var bcc: [String]
    var subject: String
    var body: String
    var createdAt: Date
    var extraHeaders: [String: String]

    init(
        id: UUID = UUID(),
        accountID: UUID,
        accountEmail: String,
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        createdAt: Date = Date(),
        extraHeaders: [String: String] = [:]
    ) {
        self.id = id
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.body = body
        self.createdAt = createdAt
        self.extraHeaders = extraHeaders
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        accountID = try container.decode(UUID.self, forKey: .accountID)
        accountEmail = try container.decode(String.self, forKey: .accountEmail)
        to = try container.decode([String].self, forKey: .to)
        cc = try container.decodeIfPresent([String].self, forKey: .cc) ?? []
        bcc = try container.decodeIfPresent([String].self, forKey: .bcc) ?? []
        subject = try container.decode(String.self, forKey: .subject)
        body = try container.decode(String.self, forKey: .body)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        extraHeaders = try container.decodeIfPresent([String: String].self, forKey: .extraHeaders) ?? [:]
    }
}

struct IMAPPreset: Identifiable, Hashable, Sendable {
    var id: String { name }
    var name: String
    var imapHost: String
    var imapPort: Int
    var imapStartTLS: Bool
    var smtpHost: String
    var smtpPort: Int
    var smtpStartTLS: Bool

    static let all: [IMAPPreset] = [
        IMAPPreset(name: "Custom", imapHost: "", imapPort: 993, imapStartTLS: false, smtpHost: "", smtpPort: 465, smtpStartTLS: false),
        IMAPPreset(name: "iCloud", imapHost: "imap.mail.me.com", imapPort: 993, imapStartTLS: false, smtpHost: "smtp.mail.me.com", smtpPort: 587, smtpStartTLS: true),
        IMAPPreset(name: "Fastmail", imapHost: "imap.fastmail.com", imapPort: 993, imapStartTLS: false, smtpHost: "smtp.fastmail.com", smtpPort: 465, smtpStartTLS: false),
        IMAPPreset(name: "Yahoo", imapHost: "imap.mail.yahoo.com", imapPort: 993, imapStartTLS: false, smtpHost: "smtp.mail.yahoo.com", smtpPort: 465, smtpStartTLS: false),
        IMAPPreset(name: "Gmail (app password)", imapHost: "imap.gmail.com", imapPort: 993, imapStartTLS: false, smtpHost: "smtp.gmail.com", smtpPort: 465, smtpStartTLS: false),
        IMAPPreset(name: "Outlook (IMAP)", imapHost: "outlook.office365.com", imapPort: 993, imapStartTLS: false, smtpHost: "smtp.office365.com", smtpPort: 587, smtpStartTLS: true)
    ]
}

enum MailMCPError: LocalizedError {
    case vaultLocked
    case vaultNotFound
    case vaultExists
    case wrongPassphrase
    case crypto(String)
    case accountNotFound
    case safetyDenied(String)
    case provider(String)
    case oauth(String)
    case network(String)
    case invalidInput(String)
    case conflict(String)
    case notImplemented(String)
    case ambiguousAccount(String)
    case timeout(String)
    case cancelled(String)

    var errorDescription: String? {
        switch self {
        case .vaultLocked: return "Unlock MailMCP and enter your vault passphrase."
        case .vaultNotFound: return "No vault found. Create or import one in MailMCP."
        case .vaultExists: return "A vault already exists at this location."
        case .wrongPassphrase: return "Incorrect vault passphrase."
        case .crypto(let m): return "Vault crypto error: \(m)"
        case .accountNotFound: return "No matching mail account."
        case .safetyDenied(let m): return m
        case .provider(let m): return m
        case .oauth(let m): return m
        case .network(let m): return m
        case .invalidInput(let m): return m
        case .conflict(let m): return m
        case .notImplemented(let m): return m
        case .ambiguousAccount(let m): return m
        case .timeout(let m): return m
        case .cancelled(let m): return m
        }
    }
}

extension MailMCPError {
    /// SwiftNIO reports an unreachable server as "NIOConnectionError error 1". Rewrites connection failures into
    /// something a person can act on; other errors pass through unchanged.
    static func explainingConnection(_ error: Error, host: String, port: Int) -> Error {
        if error is MailMCPError || error is CancellationError { return error }
        let detail = "\(String(reflecting: type(of: error))) \(error)".lowercased()
        let server = "\(host):\(port)"
        if detail.contains("connection refused") {
            return MailMCPError.network(
                "\(server) refused the connection. Check the server name and port in this account’s settings."
            )
        }
        if detail.contains("nioconnectionerror") || detail.contains("unreachable") || detail.contains("network is down")
            || detail.contains("not connected") || detail.contains("nodename nor servname") {
            return MailMCPError.network(
                "Can’t reach \(server). You appear to be offline, or the server name is wrong. Check your internet connection; background sync will try again on its own."
            )
        }
        if detail.contains("timed out") {
            return MailMCPError.network(
                "\(server) didn’t respond in time. Your connection may be slow or down; background sync will try again on its own."
            )
        }
        return error
    }
}

enum JSONCoders {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static let prettyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
