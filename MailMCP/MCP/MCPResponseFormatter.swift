import Foundation

/// Shapes and encodes MCP tool responses compactly without dropping actionable information.
/// Pure data transformation: no UI, AppState, or SQLite dependencies.
enum MCPResponseFormatter {
    struct AccountInput: Sendable {
        var id: UUID
        var email: String
        var provider: String
        var displayName: String
        var lastError: String?
        var vaultID: String
        var vaultName: String
    }

    // MARK: - Compact JSON Encoding

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> String {
        let data = try makeEncoder().encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    static func encodeJSONObject(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Body Cleaning

    /// Produces a clean agent-readable body, using smart HTML-to-Markdown-lite extraction when `body`
    /// is empty, markup, a stub placeholder, or pre-flattened from HTML-only mail.
    static func cleanBody(_ body: String, html: String?) -> String {
        MCPHTMLContent.extract(body: body, html: html).body
    }

    // MARK: - Shared Compact Sub-Models

    struct CompactFreshness: Encodable, Sendable {
        var syncedAt: Date?
        /// Omitted when `"idle"` unless `alwaysIncludeState` is true (e.g. `sync_accounts`).
        var syncState: String?
        var syncProgress: String?
        var syncIssue: String?
        /// Only emitted when `false` (headers-only mailbox where bodies/attachments aren't indexed).
        var bodiesSearchable: Bool?

        init(_ freshness: MailboxFreshness, alwaysIncludeState: Bool = false) {
            self.syncedAt = freshness.syncedAt
            self.syncState = (alwaysIncludeState || freshness.syncState != "idle") ? freshness.syncState : nil
            self.syncProgress = freshness.syncProgress
            self.syncIssue = freshness.syncIssue
            self.bodiesSearchable = freshness.bodiesSearchable ? nil : false
        }
    }

    struct CompactContact: Encodable, Sendable {
        var address: String
        var name: String?
        var count: Int

        init(_ contact: MailContact) {
            self.address = contact.address
            let trimmedName = contact.name.trimmingCharacters(in: .whitespacesAndNewlines)
            self.name = (!trimmedName.isEmpty && trimmedName != contact.address) ? trimmedName : nil
            self.count = contact.count
        }
    }

    // MARK: - list_accounts

    private struct VaultMeta: Encodable, Sendable {
        var id: String
        var name: String
    }

    private struct CompactAccountRow: Encodable, Sendable {
        var id: String
        var email: String
        var provider: String
        var display_name: String?
        var last_error: String?
        var vault_id: String?
    }

    private struct AccountsPayload: Encodable, Sendable {
        var vault: VaultMeta?
        var vaults: [VaultMeta]?
        var accounts: [CompactAccountRow]
    }

    static func formatAccounts(_ inputs: [AccountInput]) throws -> String {
        var seenVaultIDs = Set<String>()
        var vaults: [VaultMeta] = []
        for input in inputs {
            if !input.vaultID.isEmpty, seenVaultIDs.insert(input.vaultID).inserted {
                vaults.append(VaultMeta(id: input.vaultID, name: input.vaultName))
            }
        }
        let multiVault = vaults.count > 1
        let rows = inputs.map { input -> CompactAccountRow in
            let trimmedDisplay = input.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (!trimmedDisplay.isEmpty && trimmedDisplay != input.email) ? trimmedDisplay : nil
            let lastError = input.lastError.flatMap { $0.isEmpty ? nil : $0 }
            return CompactAccountRow(
                id: input.id.uuidString,
                email: input.email,
                provider: input.provider,
                display_name: displayName,
                last_error: lastError,
                vault_id: multiVault ? input.vaultID : nil
            )
        }
        let payload = AccountsPayload(
            vault: vaults.count == 1 ? vaults[0] : nil,
            vaults: multiVault ? vaults : nil,
            accounts: rows
        )
        return try encode(payload)
    }

    // MARK: - get_message & get_thread

    struct CompactMessage: Encodable, Sendable {
        var id: String
        var accountID: String?
        var accountEmail: String?
        var threadID: String?
        var from: String
        var to: [String]?
        var cc: [String]?
        var bcc: [String]?
        var subject: String?
        var date: Date?
        var body: String
        var bodyHTML: String?
        var hasHTML: Bool?
        var links: [MCPHTMLContent.ExtractedLink]?
        var linksOmitted: Int?
        var quotesTrimmed: Bool?
        var isUnread: Bool
        var labels: [String]?
        var attachments: [MailAttachmentMeta]?
        var mailbox: String?
        var mailboxKind: String?
        var rfcMessageID: String?
        var tags: [String]?
        var link: String
    }

    static func formatMessage(
        _ message: MailMessage,
        includeHTML: Bool = false
    ) throws -> String {
        let compact = makeCompactMessage(
            message,
            includeAccountFields: true,
            includeThreadID: true,
            omitSubject: false,
            includeHTML: includeHTML,
            priorNormalizedBodies: nil
        ).compact
        return try encode(compact)
    }

    private struct CompactThreadPayload: Encodable, Sendable {
        var account: String
        var accountID: String
        var threadID: String
        var total: Int
        var returned: Int
        var hasOlder: Bool
        var olderCount: Int?
        var nextCursor: String?
        var messages: [CompactMessage]
        var unavailable: [String]?
        var freshness: CompactFreshness
    }

    static func formatThread(
        _ response: LocalThreadResponse,
        includeHTML: Bool = false,
        includeQuotes: Bool = false
    ) throws -> String {
        let firstSubject = response.messages.first?.subject
        var priorNormalizedBodies: [String] = []
        var compactMessages: [CompactMessage] = []
        compactMessages.reserveCapacity(response.messages.count)

        for (index, message) in response.messages.enumerated() {
            let built = makeCompactMessage(
                message,
                includeAccountFields: false,
                includeThreadID: false,
                omitSubject: index > 0 && message.subject == firstSubject,
                includeHTML: includeHTML,
                priorNormalizedBodies: (index > 0 && !includeQuotes) ? priorNormalizedBodies : nil
            )
            compactMessages.append(built.compact)
            let normalizedFull = normalizeTextForQuoteMatch(built.fullCleanedBody)
            if !normalizedFull.isEmpty {
                priorNormalizedBodies.append(normalizedFull)
            }
        }
        let olderCount = response.hasOlder ? max(response.total - response.returned, 0) : nil
        let payload = CompactThreadPayload(
            account: response.account,
            accountID: response.accountID,
            threadID: response.threadID,
            total: response.total,
            returned: response.returned,
            hasOlder: response.hasOlder,
            olderCount: olderCount,
            nextCursor: response.nextCursor,
            messages: compactMessages,
            unavailable: response.unavailable.isEmpty ? nil : response.unavailable,
            freshness: CompactFreshness(response.freshness)
        )
        return try encode(payload)
    }

    private static func makeCompactMessage(
        _ message: MailMessage,
        includeAccountFields: Bool,
        includeThreadID: Bool,
        omitSubject: Bool,
        includeHTML: Bool,
        priorNormalizedBodies: [String]?
    ) -> (compact: CompactMessage, fullCleanedBody: String) {
        let extracted = MCPHTMLContent.extract(body: message.body, html: message.bodyHTML)
        let fullCleanedBody = extracted.body
        var body = fullCleanedBody
        var quotesTrimmed: Bool? = nil
        if let priorNormalizedBodies, !priorNormalizedBodies.isEmpty,
           let split = MailQuote.split(plainText: body),
           isQuotedBlockAlreadyPresent(split.quoted, inPriorNormalizedBodies: priorNormalizedBodies) {
            body = split.reply
            quotesTrimmed = true
        }
        let hasRawHTML = message.bodyHTML.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let link = MessageLink(accountID: message.accountID, messageID: message.id).url.absoluteString
        let distinctRFCID: String? = {
            guard let rfc = message.rfcMessageID, !rfc.isEmpty, rfc != message.threadID else { return nil }
            return rfc
        }()
        let compact = CompactMessage(
            id: message.id,
            accountID: includeAccountFields ? message.accountID.uuidString : nil,
            accountEmail: includeAccountFields ? message.accountEmail : nil,
            threadID: includeThreadID ? message.threadID : nil,
            from: message.from,
            to: message.to.isEmpty ? nil : message.to,
            cc: message.cc.isEmpty ? nil : message.cc,
            bcc: message.bcc.isEmpty ? nil : message.bcc,
            subject: omitSubject ? nil : message.subject,
            date: message.date,
            body: body,
            bodyHTML: (includeHTML && hasRawHTML) ? message.bodyHTML : nil,
            hasHTML: (!includeHTML && hasRawHTML) ? true : nil,
            links: (!includeHTML && !extracted.links.isEmpty) ? extracted.links : nil,
            linksOmitted: (!includeHTML && extracted.linksOmitted > 0) ? extracted.linksOmitted : nil,
            quotesTrimmed: quotesTrimmed,
            isUnread: message.isUnread,
            labels: message.labels.isEmpty ? nil : message.labels,
            attachments: message.attachments.isEmpty ? nil : message.attachments,
            mailbox: message.mailbox,
            mailboxKind: compactMailboxKind(mailbox: message.mailbox, kind: message.mailboxKind),
            rfcMessageID: distinctRFCID,
            tags: (message.tags?.isEmpty == false) ? message.tags : nil,
            link: link
        )
        return (compact, fullCleanedBody)
    }

    /// Returns true only when every non-empty paragraph of the quoted body (after stripping quote markers
    /// and standard reply header lines) already appears verbatim in an earlier message on this page.
    private static func isQuotedBlockAlreadyPresent(_ quoted: String, inPriorNormalizedBodies priorBodies: [String]) -> Bool {
        let paragraphs = normalizedQuoteParagraphs(from: quoted)
        guard !paragraphs.isEmpty else { return false }
        return paragraphs.allSatisfy { paragraph in
            priorBodies.contains { $0.contains(paragraph) }
        }
    }

    private static func normalizeTextForQuoteMatch(_ text: String) -> String {
        normalizedQuoteParagraphs(from: text).joined(separator: " ")
    }

    private static func normalizedQuoteParagraphs(from text: String) -> [String] {
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var paragraphs: [String] = []
        var current: [String] = []
        var index = 0
        while index < rawLines.count {
            var line = rawLines[index].trimmingCharacters(in: .whitespaces)
            while line.hasPrefix(">") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty {
                if !current.isEmpty {
                    paragraphs.append(collapseQuoteWhitespace(current.joined(separator: " ")))
                    current.removeAll()
                }
                index += 1
                continue
            }
            // Skip standard reply attribution lines (English, Chinese, Original Message divider, Outlook header lines).
            if isQuoteHeaderLine(line, nextLine: index + 1 < rawLines.count ? rawLines[index + 1] : nil) {
                if !current.isEmpty {
                    paragraphs.append(collapseQuoteWhitespace(current.joined(separator: " ")))
                    current.removeAll()
                }
                // Consume wrapped 2-line "On ...\nwrote:" or "在...\n写道：" header.
                if (line.hasPrefix("On ") && !line.hasSuffix("wrote:"))
                    || (line.hasPrefix("在") && !line.hasSuffix("写道：") && !line.hasSuffix("写道:") && !line.hasSuffix("寫道：") && !line.hasSuffix("寫道:")) {
                    index += 2
                } else {
                    index += 1
                }
                continue
            }
            current.append(line)
            index += 1
        }
        if !current.isEmpty {
            paragraphs.append(collapseQuoteWhitespace(current.joined(separator: " ")))
        }
        return paragraphs.filter { !$0.isEmpty }
    }

    private static func isQuoteHeaderLine(_ line: String, nextLine: String?) -> Bool {
        let nextTrimmed = nextLine?.trimmingCharacters(in: .whitespaces) ?? ""
        if line.range(of: #"^-{2,}\s*Original Message\s*-{2,}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if line.range(of: #"^_{8,}$"#, options: .regularExpression) != nil {
            return true
        }
        if line.hasPrefix("On "), line.hasSuffix("wrote:") || nextTrimmed.hasSuffix("wrote:") {
            return true
        }
        if line.hasPrefix("在"),
           line.hasSuffix("写道：") || line.hasSuffix("写道:") || line.hasSuffix("寫道：") || line.hasSuffix("寫道:")
           || nextTrimmed.hasSuffix("写道：") || nextTrimmed.hasSuffix("写道:") || nextTrimmed.hasSuffix("寫道：") || nextTrimmed.hasSuffix("寫道:") {
            return true
        }
        if line.range(of: #"^(From|Sent|Date|To|Cc|Subject|发件人|发送时间|收件人|主题)\s*[:：]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    private static func collapseQuoteWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    // MARK: - search_messages

    struct CompactAccountReport: Encodable, Sendable {
        var account: String
        var accountID: String?
        var status: String
        var total: Int
        /// Omitted when `true` (default healthy state) to keep per-account headers compact.
        var complete: Bool?
        var incompleteFolders: [LocalFolderCoverage]?
        var freshness: CompactFreshness
    }

    struct OtherAccountsSummary: Encodable, Sendable {
        var count: Int
        var complete: Bool
        var oldestSyncedAt: Date?
        var newestSyncedAt: Date?
    }

    struct CompactMessageSummary: Encodable, Sendable {
        var id: String
        var accountID: String?
        var accountEmail: String?
        var threadID: String?
        var from: String
        var to: [String]?
        var subject: String
        var date: Date?
        var snippet: String?
        var isUnread: Bool?
        var labels: [String]?
        var mailbox: String?
        var mailboxKind: String?
        var tags: [String]?
        var link: String
    }

    private struct CompactSearchPayload: Encodable, Sendable {
        var status: String
        var query: String?
        var mailbox: String
        var total: Int
        var returned: Int
        var limit: Int
        var hasMore: Bool
        var nextCursor: String?
        var accounts: [CompactAccountReport]?
        var otherAccounts: OtherAccountsSummary?
        var messages: [CompactMessageSummary]
        var note: String?
    }

    /// Default staleness window: 0-match accounts older than 24h behind the freshest searched account
    /// remain expanded in `accounts[]` so agents can target them for `sync_accounts` directly.
    static let defaultStaleWindowSeconds: TimeInterval = 24 * 3600

    /// Collapses healthy, fresh, complete, idle, 0-match accounts when more than 3 accounts are searched,
    /// while preserving full freshness/error details for every matched, stale, or non-healthy account.
    static func formatSearch(
        _ response: LocalSearchResponse,
        includeAllAccounts: Bool = false,
        freshSince: Date? = nil,
        ambiguousEmails: Set<String> = []
    ) throws -> String {
        let shouldFold = !includeAllAccounts && response.accounts.count > 3
        let hasQuery = !response.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let singleAccountSearch = response.accounts.count == 1

        var collidingEmails = Set(ambiguousEmails.map { $0.lowercased() })
        let localEmailCounts = Dictionary(grouping: response.accounts, by: { $0.account.lowercased() }).mapValues(\.count)
        for (email, count) in localEmailCounts where count > 1 {
            collidingEmails.insert(email)
        }

        let maxSyncedAt = response.accounts.compactMap(\.freshness.syncedAt).max()
        let staleCutoff: Date? = freshSince ?? maxSyncedAt?.addingTimeInterval(-defaultStaleWindowSeconds)

        var shownReports: [CompactAccountReport] = []
        var foldedCount = 0
        var oldestSynced: Date?
        var newestSynced: Date?

        for report in response.accounts {
            let isFresh: Bool = {
                guard let synced = report.freshness.syncedAt else { return false }
                if let staleCutoff { return synced >= staleCutoff }
                return true
            }()
            let isHealthyZero = report.total == 0
                && report.complete
                && report.status == MailSearchStatus.noMatches
                && (report.incompleteFolders?.isEmpty ?? true)
                && report.freshness.syncState == "idle"
                && report.freshness.syncIssue == nil
                && (!hasQuery || report.freshness.bodiesSearchable)
                && isFresh

            if shouldFold && isHealthyZero {
                foldedCount += 1
                if let synced = report.freshness.syncedAt {
                    oldestSynced = oldestSynced.map { min($0, synced) } ?? synced
                    newestSynced = newestSynced.map { max($0, synced) } ?? synced
                }
            } else {
                let needsUUID = singleAccountSearch || collidingEmails.contains(report.account.lowercased())
                shownReports.append(CompactAccountReport(
                    account: report.account,
                    accountID: needsUUID ? report.accountID : nil,
                    status: report.status,
                    total: report.total,
                    complete: report.complete ? nil : false,
                    incompleteFolders: report.incompleteFolders,
                    freshness: CompactFreshness(report.freshness)
                ))
            }
        }

        let compactMessages = response.messages.map { msg -> CompactMessageSummary in
            let link = MessageLink(accountID: msg.accountID, messageID: msg.id).url.absoluteString
            let isAmbiguous = collidingEmails.contains(msg.accountEmail.lowercased())
            return CompactMessageSummary(
                id: msg.id,
                accountID: (!singleAccountSearch && isAmbiguous) ? msg.accountID.uuidString : nil,
                accountEmail: singleAccountSearch ? nil : msg.accountEmail,
                threadID: msg.threadID,
                from: msg.from,
                to: msg.to.isEmpty ? nil : msg.to,
                subject: msg.subject,
                date: msg.date,
                snippet: msg.snippet.isEmpty ? nil : msg.snippet,
                isUnread: msg.isUnread,
                labels: msg.labels.isEmpty ? nil : msg.labels,
                mailbox: msg.mailbox,
                mailboxKind: compactMailboxKind(mailbox: msg.mailbox, kind: msg.mailboxKind),
                tags: (msg.tags?.isEmpty == false) ? msg.tags : nil,
                link: link
            )
        }

        // Keep `note` whenever status isn't routine `ok`, or when LocalMailSearch appended an actionable warning.
        let keepNote = response.status != MailSearchStatus.ok
            || response.note.contains("bodiesSearchable=false")
            || response.note.contains("limit is capped")

        let payload = CompactSearchPayload(
            status: response.status,
            query: response.query.isEmpty ? nil : response.query,
            mailbox: response.mailbox,
            total: response.total,
            returned: response.returned,
            limit: response.limit,
            hasMore: response.hasMore,
            nextCursor: response.nextCursor,
            accounts: shownReports.isEmpty ? nil : shownReports,
            otherAccounts: foldedCount > 0
                ? OtherAccountsSummary(
                    count: foldedCount,
                    complete: true,
                    oldestSyncedAt: oldestSynced,
                    newestSyncedAt: newestSynced
                )
                : nil,
            messages: compactMessages,
            note: keepNote ? response.note : nil
        )
        return try encode(payload)
    }

    // MARK: - list_threads

    private struct CompactThreadItem: Encodable, Sendable {
        var id: String
        var subject: String
        var participants: [String]
        var snippet: String?
        var date: Date?
        var messageCount: Int
        var isUnread: Bool
        var tags: [String]?
    }

    private struct CompactThreadsPayload: Encodable, Sendable {
        var account: String
        var accountID: String
        var query: String?
        var mailbox: String
        var total: Int
        var returned: Int
        var limit: Int
        var hasMore: Bool
        var nextCursor: String?
        var threads: [CompactThreadItem]
        var freshness: CompactFreshness
    }

    static func formatThreads(_ response: LocalThreadsResponse) throws -> String {
        let items = response.threads.map { thread in
            CompactThreadItem(
                id: thread.id,
                subject: thread.subject,
                participants: thread.participants,
                snippet: thread.snippet.isEmpty ? nil : thread.snippet,
                date: thread.date,
                messageCount: thread.messageCount,
                isUnread: thread.isUnread,
                tags: (thread.tags?.isEmpty == false) ? thread.tags : nil
            )
        }
        let payload = CompactThreadsPayload(
            account: response.account,
            accountID: response.accountID,
            query: response.query.isEmpty ? nil : response.query,
            mailbox: response.mailbox,
            total: response.total,
            returned: response.returned,
            limit: response.limit,
            hasMore: response.hasMore,
            nextCursor: response.nextCursor,
            threads: items,
            freshness: CompactFreshness(response.freshness)
        )
        return try encode(payload)
    }

    // MARK: - inbox_digest

    private struct CompactDigestPayload: Encodable, Sendable {
        var account: String
        var accountID: String
        var inboxTotal: Int
        var inboxUnread: Int
        var snoozed: Int
        var needsReply: [CompactMessageSummary]
        /// Subset of `needsReply` message ids older than 7 days (avoids duplicating full message objects).
        var agingUnreadIDs: [String]?
        /// Defensive fallback: full summaries for any aging unread message not already present in `needsReply`.
        var agingUnreadExtra: [CompactMessageSummary]?
        var topSenders: [CompactContact]
        var freshness: CompactFreshness?
    }

    static func formatDigest(_ digest: InboxDigest, accountID: UUID) throws -> String {
        func makeDigestSummary(_ msg: MailSummary) -> CompactMessageSummary {
            CompactMessageSummary(
                id: msg.id,
                accountID: nil,
                accountEmail: nil,
                threadID: msg.threadID,
                from: msg.from,
                to: msg.to.isEmpty ? nil : msg.to,
                subject: msg.subject,
                date: msg.date,
                snippet: msg.snippet.isEmpty ? nil : msg.snippet,
                isUnread: nil, // every entry in inbox_digest.needsReply is unread in INBOX
                labels: msg.labels.isEmpty ? nil : msg.labels,
                mailbox: nil,
                mailboxKind: nil,
                tags: (msg.tags?.isEmpty == false) ? msg.tags : nil,
                link: MessageLink(accountID: msg.accountID, messageID: msg.id).url.absoluteString
            )
        }

        let needsReply = digest.needsReply.map(makeDigestSummary)
        let needsReplyIDs = Set(needsReply.map(\.id))
        var agingIDs: [String] = []
        var agingExtra: [CompactMessageSummary] = []
        for msg in digest.agingUnread {
            if needsReplyIDs.contains(msg.id) {
                agingIDs.append(msg.id)
            } else {
                agingExtra.append(makeDigestSummary(msg))
            }
        }
        let payload = CompactDigestPayload(
            account: digest.account,
            accountID: accountID.uuidString,
            inboxTotal: digest.inboxTotal,
            inboxUnread: digest.inboxUnread,
            snoozed: digest.snoozed,
            needsReply: needsReply,
            agingUnreadIDs: agingIDs.isEmpty ? nil : agingIDs,
            agingUnreadExtra: agingExtra.isEmpty ? nil : agingExtra,
            topSenders: digest.topSenders.map(CompactContact.init),
            freshness: digest.freshness.map { CompactFreshness($0) }
        )
        return try encode(payload)
    }

    // MARK: - list_folders, list_tags, list_contacts / suggest_recipients

    private struct CompactFolderRow: Encodable, Sendable {
        var name: String
        var messages: Int?
        var unseen: Int?
        /// Omitted when `true` (normal selectable folder); emitted as `false` for containers like `[Gmail]`.
        var selectable: Bool?
        var remoteID: String?
    }

    private struct CompactFolderCensus: Encodable, Sendable {
        var account: String
        var folderCount: Int
        var folders: [CompactFolderRow]
        var freshness: CompactFreshness
        var note: String?
    }

    static func formatFolders(
        account: String,
        folders: [MailFolderCount],
        freshness: MailboxFreshness
    ) throws -> String {
        let rows = folders.map { folder in
            CompactFolderRow(
                name: folder.name,
                messages: folder.messages,
                unseen: folder.unseen,
                selectable: folder.selectable ? nil : false,
                remoteID: folder.remoteID
            )
        }
        let payload = CompactFolderCensus(
            account: account,
            folderCount: rows.count,
            folders: rows,
            freshness: CompactFreshness(freshness),
            note: rows.isEmpty ? "No folders stored yet. Call sync_accounts, then list again." : nil
        )
        return try encode(payload)
    }

    private struct CompactTagListing: Encodable, Sendable {
        var account: String?
        var tags: [TagSummary]
    }

    static func formatTags(account: String?, tags: [TagSummary]) throws -> String {
        try encode(CompactTagListing(account: account, tags: tags))
    }

    private struct CompactContactList: Encodable, Sendable {
        var account: String
        var contacts: [CompactContact]
        var freshness: CompactFreshness
    }

    static func formatContacts(
        account: String,
        contacts: [MailContact],
        freshness: MailboxFreshness
    ) throws -> String {
        try encode(CompactContactList(
            account: account,
            contacts: contacts.map(CompactContact.init),
            freshness: CompactFreshness(freshness)
        ))
    }

    // MARK: - Helpers

    /// Omits `mailboxKind` when it adds no information beyond `mailbox` (e.g. `INBOX`/`inbox` or generic `other`).
    static func compactMailboxKind(mailbox: String?, kind: String?) -> String? {
        guard let kind, !kind.isEmpty, kind != MailboxKind.other.rawValue else { return nil }
        if let mailbox, mailbox.lowercased() == kind.lowercased() {
            return nil
        }
        return kind
    }
}
