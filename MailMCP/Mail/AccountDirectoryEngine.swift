import Foundation

/// Lightweight local cache row scanned by `AccountDirectoryEngine` to build a per-account purpose overview.
struct AccountDirectoryMessageRow: Sendable, Equatable {
    var contentKey: String
    var from: String
    var to: [String]
    var cc: [String]
    var date: Date?
    var mailboxKind: String?
    var isUnread: Bool
}

protocol AccountDirectorySource: Sendable {
    func directoryMessageRows(accountID: UUID, includeSpamAndTrash: Bool) -> [AccountDirectoryMessageRow]
}

enum AccountDirectoryKind: String, Codable, Sendable, CaseIterable {
    case service
    case person

    var title: String {
        switch self {
        case .service: return "Service"
        case .person: return "Person"
        }
    }
}

enum AccountDirectoryDomainGrouping: String, Codable, Sendable {
    case groupByDomain
    case splitByAddress
}

struct AccountDirectoryOverrides: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    /// Manual domain-level grouping preference keyed by lowercase root domain (e.g. `"acme.com": .splitByAddress`).
    var domainGrouping: [String: AccountDirectoryDomainGrouping] = [:]
    /// Manual kind override keyed by entry id (`"domain:<domain>"` or `"addr:<email>"`).
    var kindOverrides: [String: AccountDirectoryKind] = [:]

    enum CodingKeys: String, CodingKey {
        case schemaVersion, domainGrouping, kindOverrides
    }

    init(
        schemaVersion: Int = currentSchemaVersion,
        domainGrouping: [String: AccountDirectoryDomainGrouping] = [:],
        kindOverrides: [String: AccountDirectoryKind] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.domainGrouping = domainGrouping
        self.kindOverrides = kindOverrides
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        domainGrouping = try c.decodeIfPresent([String: AccountDirectoryDomainGrouping].self, forKey: .domainGrouping) ?? [:]
        kindOverrides = try c.decodeIfPresent([String: AccountDirectoryKind].self, forKey: .kindOverrides) ?? [:]
    }

    var isEmpty: Bool {
        domainGrouping.isEmpty && kindOverrides.isEmpty
    }
}

/// Persists local user overrides for how domains and contacts are classified in Account Overview.
final class AccountDirectoryOverrideStore: @unchecked Sendable {
    static let shared = AccountDirectoryOverrideStore()

    private let url: URL
    private let lock = NSLock()
    private var cached: AccountDirectoryOverrides?

    init(url: URL = Paths.accountDirectoryOverridesURL) {
        self.url = url
    }

    func load() -> AccountDirectoryOverrides {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONCoders.decoder.decode(AccountDirectoryOverrides.self, from: data) {
            cached = decoded
            return decoded
        }
        let empty = AccountDirectoryOverrides()
        cached = empty
        return empty
    }

    func save(_ overrides: AccountDirectoryOverrides) {
        lock.lock()
        cached = overrides
        lock.unlock()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONCoders.encoder.encode(overrides) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func setDomainGrouping(_ grouping: AccountDirectoryDomainGrouping?, for domain: String) {
        let key = domain.lowercased()
        var current = load()
        if let grouping {
            current.domainGrouping[key] = grouping
        } else {
            current.domainGrouping.removeValue(forKey: key)
        }
        save(current)
    }

    func setKindOverride(_ kind: AccountDirectoryKind?, for entryID: String) {
        let key = entryID.lowercased()
        var current = load()
        if let kind {
            current.kindOverrides[key] = kind
        } else {
            current.kindOverrides.removeValue(forKey: key)
        }
        save(current)
    }

    func resetEntry(entryID: String, domain: String) {
        var current = load()
        current.kindOverrides.removeValue(forKey: entryID.lowercased())
        current.domainGrouping.removeValue(forKey: domain.lowercased())
        save(current)
    }
}

struct AccountDirectoryAddressStat: Identifiable, Sendable, Equatable, Hashable {
    var id: String { email }
    var email: String
    var displayName: String
    var totalCount: Int
    var receivedCount: Int
    var sentCount: Int
    var firstSeen: Date?
    var lastSeen: Date?
}

struct AccountDirectoryEntry: Identifiable, Sendable, Equatable, Hashable {
    enum Grouping: Sendable, Equatable, Hashable {
        case domain(String)
        case address(String)
    }

    var id: String
    var grouping: Grouping
    var kind: AccountDirectoryKind
    var isManuallyOverridden: Bool
    var displayName: String
    var domain: String
    var primaryAddress: String
    var addresses: [AccountDirectoryAddressStat]
    var firstSeen: Date?
    var lastSeen: Date?
    var totalCount: Int
    var receivedCount: Int
    var sentCount: Int
    var unreadCount: Int

    var addressSet: Set<String> {
        Set(addresses.map(\.email))
    }
}

struct AccountDirectorySummary: Sendable, Equatable {
    var totalMessages: Int = 0
    var serviceCount: Int = 0
    var personCount: Int = 0
    var distinctAddressCount: Int = 0
    var earliestDate: Date?
    var latestDate: Date?
    var topServices: [AccountDirectoryEntry] = []
    var topPeople: [AccountDirectoryEntry] = []
}

struct AccountDirectorySnapshot: Sendable, Equatable {
    var summary: AccountDirectorySummary
    var entries: [AccountDirectoryEntry]
    var includeSpamAndTrash: Bool
}

enum AccountDirectoryClassifier {
    /// Common personal webmail / freemail domains that default to individual-contact grouping.
    static let publicEmailDomains: Set<String> = [
        "gmail.com", "googlemail.com",
        "icloud.com", "me.com", "mac.com",
        "outlook.com", "hotmail.com", "live.com", "msn.com",
        "yahoo.com", "ymail.com", "rocketmail.com",
        "proton.me", "protonmail.com", "pm.me",
        "fastmail.com", "fastmail.fm",
        "aol.com", "zoho.com", "hey.com", "mail.com", "gmx.com", "gmx.de", "web.de",
        "qq.com", "foxmail.com", "163.com", "126.com", "yeah.net", "sina.com", "sohu.com",
        "naver.com", "daum.net", "hanmail.net",
        "yandex.ru", "yandex.com", "mail.ru"
    ]

    /// Common second-level public suffixes so `alerts@mail.amazon.co.uk` maps to `amazon.co.uk`.
    private static let multiPartPublicSuffixes: Set<String> = [
        "co.uk", "org.uk", "gov.uk", "ac.uk", "me.uk",
        "com.cn", "net.cn", "org.cn", "edu.cn", "gov.cn",
        "com.hk", "edu.hk", "org.hk",
        "com.tw", "edu.tw", "org.tw",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp",
        "com.au", "net.au", "org.au", "edu.au", "gov.au",
        "co.nz", "org.nz", "govt.nz",
        "co.kr", "or.kr", "go.kr",
        "com.sg", "org.sg", "edu.sg",
        "com.br", "org.br", "gov.br",
        "co.in", "org.in", "ac.in", "gov.in",
        "com.mx", "org.mx",
        "co.za", "org.za",
        "com.tr", "com.my", "com.ph", "com.vn", "co.id", "co.il", "co.th"
    ]

    static func parseAddress(_ raw: String) -> (name: String, email: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let email: String
        let name: String
        if let open = trimmed.lastIndex(of: "<"), let close = trimmed.lastIndex(of: ">"), open < close {
            email = trimmed[trimmed.index(after: open)..<close]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            name = trimmed[..<open]
                .trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t\r\n"))
        } else {
            let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"' \t\r\n"))
            email = cleaned.lowercased()
            name = ""
        }
        guard let at = email.lastIndex(of: "@"),
              at > email.startIndex,
              email.index(after: at) < email.endIndex else {
            return nil
        }
        let host = String(email[email.index(after: at)...])
        guard host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".") else {
            return nil
        }
        return (name, email)
    }

    static func host(ofEmail email: String) -> String? {
        guard let at = email.lastIndex(of: "@") else { return nil }
        let host = email[email.index(after: at)...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return host.isEmpty ? nil : host
    }

    /// Extracts registrable root domain (eTLD+1) from a host, collapsing mail subdomains like `mail.amazon.com` → `amazon.com`.
    static func rootDomain(ofHost host: String) -> String {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return host.lowercased() }
        if labels.count >= 3 {
            let lastTwo = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
            if multiPartPublicSuffixes.contains(lastTwo) {
                return "\(labels[labels.count - 3]).\(lastTwo)"
            }
        }
        return "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
    }

    static func isPublicDomain(_ rootDomain: String) -> Bool {
        publicEmailDomains.contains(rootDomain.lowercased())
    }

    static func friendlyServiceName(domain: String, observedNames: [String: Int]) -> String {
        // Prefer the most frequent clean sender display name if it isn't just a raw email or noisy no-reply address.
        let candidates = observedNames
            .filter { name, _ in
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 2, !trimmed.contains("@") else { return false }
                let lower = trimmed.lowercased()
                return !lower.hasPrefix("no-reply") && !lower.hasPrefix("noreply") && !lower.hasPrefix("donotreply")
            }
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key.count < rhs.key.count
            }
        if let best = candidates.first?.key {
            return best
        }
        let stem = domain.split(separator: ".").first.map(String.init) ?? domain
        return stem.prefix(1).uppercased() + stem.dropFirst()
    }
}

enum AccountDirectoryEngine {
    static func build(
        accountEmail: String,
        rows: [AccountDirectoryMessageRow],
        overrides: AccountDirectoryOverrides = AccountDirectoryOverrides(),
        includeSpamAndTrash: Bool = false
    ) -> AccountDirectorySnapshot {
        let selfEmail = accountEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        struct AddressAccumulator {
            var email: String
            var nameCounts: [String: Int] = [:]
            var totalKeys: Set<String> = []
            var receivedKeys: Set<String> = []
            var sentKeys: Set<String> = []
            var firstSeen: Date?
            var lastSeen: Date?
        }

        struct EntryAccumulator {
            var id: String
            var grouping: AccountDirectoryEntry.Grouping
            var defaultKind: AccountDirectoryKind
            var domain: String
            var isDomainOverridden: Bool
            var nameCounts: [String: Int] = [:]
            var addresses: [String: AddressAccumulator] = [:]
            var totalKeys: Set<String> = []
            var receivedKeys: Set<String> = []
            var sentKeys: Set<String> = []
            var unreadKeys: Set<String> = []
            var firstSeen: Date?
            var lastSeen: Date?
        }

        var entriesByID: [String: EntryAccumulator] = [:]
        var distinctAddresses: Set<String> = []
        var earliestOverall: Date?
        var latestOverall: Date?

        func recordInteraction(
            parsed: (name: String, email: String),
            directionIsReceived: Bool,
            row: AccountDirectoryMessageRow
        ) {
            guard parsed.email != selfEmail else { return }
            guard let host = AccountDirectoryClassifier.host(ofEmail: parsed.email) else { return }
            let root = AccountDirectoryClassifier.rootDomain(ofHost: host)
            distinctAddresses.insert(parsed.email)

            let defaultIsPublic = AccountDirectoryClassifier.isPublicDomain(root)
            let domainOverride = overrides.domainGrouping[root]
            let groupByDomain: Bool
            switch domainOverride {
            case .groupByDomain:
                groupByDomain = true
            case .splitByAddress:
                groupByDomain = false
            case nil:
                groupByDomain = !defaultIsPublic
            }

            let entryID = groupByDomain ? "domain:\(root)" : "addr:\(parsed.email)"
            let grouping: AccountDirectoryEntry.Grouping = groupByDomain ? .domain(root) : .address(parsed.email)
            let defaultKind: AccountDirectoryKind = groupByDomain ? .service : .person

            var acc = entriesByID[entryID] ?? EntryAccumulator(
                id: entryID,
                grouping: grouping,
                defaultKind: defaultKind,
                domain: root,
                isDomainOverridden: domainOverride != nil
            )

            acc.totalKeys.insert(row.contentKey)
            if directionIsReceived {
                acc.receivedKeys.insert(row.contentKey)
            } else {
                acc.sentKeys.insert(row.contentKey)
            }
            if row.isUnread {
                acc.unreadKeys.insert(row.contentKey)
            }
            if let date = row.date {
                if acc.firstSeen == nil || date < acc.firstSeen! { acc.firstSeen = date }
                if acc.lastSeen == nil || date > acc.lastSeen! { acc.lastSeen = date }
            }
            if !parsed.name.isEmpty {
                acc.nameCounts[parsed.name, default: 0] += 1
            }

            var addrAcc = acc.addresses[parsed.email] ?? AddressAccumulator(email: parsed.email)
            addrAcc.totalKeys.insert(row.contentKey)
            if directionIsReceived {
                addrAcc.receivedKeys.insert(row.contentKey)
            } else {
                addrAcc.sentKeys.insert(row.contentKey)
            }
            if !parsed.name.isEmpty {
                addrAcc.nameCounts[parsed.name, default: 0] += 1
            }
            if let date = row.date {
                if addrAcc.firstSeen == nil || date < addrAcc.firstSeen! { addrAcc.firstSeen = date }
                if addrAcc.lastSeen == nil || date > addrAcc.lastSeen! { addrAcc.lastSeen = date }
            }
            acc.addresses[parsed.email] = addrAcc
            entriesByID[entryID] = acc
        }

        for row in rows {
            if let date = row.date {
                if earliestOverall == nil || date < earliestOverall! { earliestOverall = date }
                if latestOverall == nil || date > latestOverall! { latestOverall = date }
            }

            let parsedFrom = AccountDirectoryClassifier.parseAddress(row.from)
            let isSentBySelf = (parsedFrom?.email == selfEmail) || (row.mailboxKind == "sent")

            if isSentBySelf {
                for rawRecipient in row.to + row.cc {
                    if let parsed = AccountDirectoryClassifier.parseAddress(rawRecipient) {
                        recordInteraction(parsed: parsed, directionIsReceived: false, row: row)
                    }
                }
                // If somehow mailboxKind == "sent" with a different From (e.g. alias), don't lose the counterparty.
            } else if let parsedFrom {
                recordInteraction(parsed: parsedFrom, directionIsReceived: true, row: row)
            }
        }

        let builtEntries: [AccountDirectoryEntry] = entriesByID.values.map { acc in
            let addressStats: [AccountDirectoryAddressStat] = acc.addresses.values
                .map { addr in
                    let bestName = addr.nameCounts.max { lhs, rhs in
                        lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.count > rhs.key.count
                    }?.key ?? addr.email
                    return AccountDirectoryAddressStat(
                        email: addr.email,
                        displayName: bestName,
                        totalCount: addr.totalKeys.count,
                        receivedCount: addr.receivedKeys.count,
                        sentCount: addr.sentKeys.count,
                        firstSeen: addr.firstSeen,
                        lastSeen: addr.lastSeen
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
                    return (lhs.lastSeen ?? .distantPast) > (rhs.lastSeen ?? .distantPast)
                }

            let kindOverride = overrides.kindOverrides[acc.id.lowercased()]
            let finalKind = kindOverride ?? acc.defaultKind
            let isOverridden = acc.isDomainOverridden || kindOverride != nil
            let primaryAddress = addressStats.first?.email ?? acc.domain

            let displayName: String
            switch acc.grouping {
            case .domain(let domain):
                displayName = AccountDirectoryClassifier.friendlyServiceName(
                    domain: domain,
                    observedNames: acc.nameCounts
                )
            case .address(let email):
                let bestName = acc.nameCounts.max { lhs, rhs in
                    lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key.count > rhs.key.count
                }?.key
                displayName = (bestName?.isEmpty == false ? bestName! : email)
            }

            return AccountDirectoryEntry(
                id: acc.id,
                grouping: acc.grouping,
                kind: finalKind,
                isManuallyOverridden: isOverridden,
                displayName: displayName,
                domain: acc.domain,
                primaryAddress: primaryAddress,
                addresses: addressStats,
                firstSeen: acc.firstSeen,
                lastSeen: acc.lastSeen,
                totalCount: acc.totalKeys.count,
                receivedCount: acc.receivedKeys.count,
                sentCount: acc.sentKeys.count,
                unreadCount: acc.unreadKeys.count
            )
        }
        .sorted { lhs, rhs in
            if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
            return (lhs.lastSeen ?? .distantPast) > (rhs.lastSeen ?? .distantPast)
        }

        let services = builtEntries.filter { $0.kind == .service }
        let people = builtEntries.filter { $0.kind == .person }

        let summary = AccountDirectorySummary(
            totalMessages: rows.count,
            serviceCount: services.count,
            personCount: people.count,
            distinctAddressCount: distinctAddresses.count,
            earliestDate: earliestOverall,
            latestDate: latestOverall,
            topServices: Array(services.prefix(6)),
            topPeople: Array(people.prefix(4))
        )

        return AccountDirectorySnapshot(
            summary: summary,
            entries: builtEntries,
            includeSpamAndTrash: includeSpamAndTrash
        )
    }
}

extension MailboxCacheStore: AccountDirectorySource {}
