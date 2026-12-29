import Foundation

enum MailMCPTools {
    static var definitions: [[String: Any]] {
        let disabled = ToolGateStore.loadDisabled()
        return catalog.filter { tool in
            guard let name = tool["name"] as? String else { return false }
            return !disabled.contains(name)
        }
    }

    private static let catalog: [[String: Any]] = [
        tool(
            "list_accounts",
            "List mailboxes in the active vault (or all unlocked vaults if enabled) with vault metadata.",
            [:]
        ),
        tool(
            "search_messages",
            "Search local mail across accounts (default mailbox=everywhere, incl. Spam/Trash). Never contacts a server; omitted account flags default to complete=true, syncState=idle, bodiesSearchable=true. Fresh complete 0-match accounts fold into otherAccounts (stale/incomplete/syncing accounts stay expanded); pass fresh_since or include_all_accounts=true to control folding. status: ok, partial, incomplete, no_matches. Does not mark read. Messages include mailmcp:// link.",
            [
                "account_id": stringProp("Account UUID or email (comma-separated allowed; omit for all)."),
                "account_ids": arrayProp("Optional list of account UUIDs/emails, merged with account_id."),
                "query": stringProp("Gmail syntax (local exact-word match; CJK matches char sequences; list synonyms yourself). Space=AND, ()/{}/OR=any-of (also after ops: from:(a b)), \"phrase\", -negate. Ops: from:, to: (incl. Cc/Bcc), cc:, bcc:, subject: (me=account); in:inbox|spam|trash|anywhere|<folder>; label:<name> (spaces/slashes as -); is:unread|read|starred; has:attachment, filename:<ext>, has:userlabels|nouserlabels; larger:/smaller:/size: (e.g. 5M, 100K); tag:<name> (local tags, nested incl.); after:/before:/older:/newer: YYYY-MM-DD; older_than:/newer_than: 3d|2w|6m|1y; rfc822msgid:. Unsupported Gmail ops return an error. has:attachment/filename: require bodiesSearchable."),
                "mailbox": stringProp("everywhere (default), inbox, spam, trash, all, or folder name(s) (comma-separated)."),
                "after": stringProp("Inclusive start date (YYYY-MM-DD or ISO-8601)."),
                "before": stringProp("Exclusive end date (YYYY-MM-DD or ISO-8601)."),
                "limit": numberProp("Page size (default 20, max 100)."),
                "cursor": stringProp("nextCursor from previous page."),
                "fresh_since": stringProp("Optional freshness cutoff (ISO-8601 or relative like 24h, 7d); 0-match accounts synced before this stay expanded instead of folding (default 24h behind freshest account)."),
                "include_all_accounts": boolProp("If true, list every searched account individually instead of folding fresh complete 0-match accounts into otherAccounts.")
            ]
        ),
        tool(
            "get_message",
            "Fetch one message's readable body, headers, attachments, and mailmcp:// link. Pass message_id from search_messages verbatim. Does not mark read. Omits raw bodyHTML by default (sets hasHTML:true; preserves actionable HTML links inline or in links[], reporting linksOmitted if capped).",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or provider message id."),
                "include_html": boolProp("If true, also include raw bodyHTML (default false).")
            ],
            required: ["message_id"]
        ),
        tool(
            "list_threads",
            "List local conversations newest first. Never contacts a server; check freshness.syncedAt. Pass thread id to get_thread.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Optional query (same syntax as search_messages)."),
                "mailbox": stringProp("inbox (default), everywhere, spam, trash, all, or folder name."),
                "limit": numberProp("Page size (default 20, max 100)."),
                "cursor": stringProp("nextCursor from previous page.")
            ]
        ),
        tool(
            "modify_message",
            "Archive, trash, mark read/unread, star/unstar, or add/remove a label. Requires drafts/organize safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or provider id."),
                "action": enumProp("archive, trash, markRead, markUnread, star, unstar, addLabel, removeLabel"),
                "label": stringProp("Label for addLabel/removeLabel.")
            ],
            required: ["message_id", "action"]
        ),
        tool(
            "create_draft",
            "Create a draft. Requires drafts safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "to": arrayProp("Recipient addresses."),
                "cc": arrayProp("CC addresses."),
                "bcc": arrayProp("BCC addresses."),
                "subject": stringProp("Subject."),
                "body": stringProp("Plain-text body.")
            ],
            required: ["to", "subject", "body"]
        ),
        tool(
            "send_message",
            "Send an email (requires send mode; queues pending send if confirm-before-send is on).",
            [
                "account_id": stringProp("Account UUID or email."),
                "to": arrayProp("Recipient addresses."),
                "cc": arrayProp("CC addresses."),
                "bcc": arrayProp("BCC addresses."),
                "subject": stringProp("Subject."),
                "body": stringProp("Plain-text body.")
            ],
            required: ["to", "subject", "body"]
        ),
        tool(
            "get_attachment",
            "Download one attachment as base64 using message_id and attachment_id from get_message.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages or get_message."),
                "attachment_id": stringProp("Attachment id from get_message.")
            ],
            required: ["message_id", "attachment_id"]
        ),
        tool(
            "list_pending_sends",
            "List outbound messages awaiting in-app confirmation.",
            [:]
        ),
        tool(
            "list_folders",
            "List local folders with counts as of last sync (omitted selectable defaults to true; never contacts server; use probe_accounts for live check).",
            [
                "account_id": stringProp("Account UUID or email (optional if single account).")
            ]
        ),
        tool(
            "probe_accounts",
            "Live connection check: ping accounts and resolve inbox/spam/trash names.",
            [
                "account_id": stringProp("Account UUID/email (omit for all)."),
                "account_ids": arrayProp("Optional list of account UUIDs/emails."),
                "timeout_seconds": numberProp("Per-account deadline (default 8).")
            ]
        ),
        tool(
            "sync_accounts",
            "Trigger mailbox sync so later reads see new mail (omit account_id for all). Downloads mail; changes nothing on server.",
            [
                "account_id": stringProp("Account UUID/email (comma-separated; omit for all)."),
                "account_ids": arrayProp("Optional list of account UUIDs/emails."),
                "wait_seconds": numberProp("Wait up to N seconds for completion (default 0, max 120).")
            ]
        ),
        tool(
            "tag_messages",
            "Add/remove local MailMCP tags (Mac-only; never touches server). Target by message_ids, thread_ids (whole conversation + future replies), or query (up to 5000 local matches; empty refused). Case-insensitive; / nests (tag:work matches work/acme). Check list_tags first to reuse names.",
            [
                "account_id": stringProp("Account UUID/email (required for message_ids/thread_ids; optional/comma-separated for query)."),
                "account_ids": arrayProp("Optional account UUIDs/emails for query."),
                "message_ids": arrayProp("Message ids from search_messages or get_thread."),
                "thread_ids": arrayProp("Thread ids from list_threads (or any message id in thread)."),
                "query": stringProp("Tag all local matches of this search_messages query."),
                "mailbox": stringProp("Query folder scope: everywhere (default), inbox, spam, trash, all, or folder name."),
                "add": arrayProp("Tag names to add, e.g. [\"receipts\", \"travel/2026\"]."),
                "remove": arrayProp("Tag names to remove."),
                "color": stringProp("Optional color for added tags: red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown, gray, none.")
            ]
        ),
        tool(
            "list_tags",
            "List local MailMCP tags with stored message and conversation counts. Search via tag:name.",
            [
                "account_id": stringProp("Optional account UUID/email to scope counts.")
            ]
        ),
        tool(
            "confirm_send",
            "Confirm a pending send after explicit user approval (requires send mode).",
            [
                "pending_id": stringProp("Pending send UUID from send_message or list_pending_sends.")
            ],
            required: ["pending_id"]
        ),
        tool(
            "get_thread",
            "Read a conversation oldest-first (returns newest limit messages; use nextCursor when hasOlder=true). Downloads header-only messages once. Omits raw HTML and verified-duplicate quoted blocks on follow-up messages by default (omitted subject inherits message 0).",
            [
                "account_id": stringProp("Account UUID or email."),
                "thread_id": stringProp("Thread id or any message id in the thread."),
                "limit": numberProp("Messages per page (default 20, max 100)."),
                "cursor": stringProp("nextCursor for older messages."),
                "include_html": boolProp("If true, include raw bodyHTML on messages (default false)."),
                "include_quotes": boolProp("If true, keep repeated quoted reply blocks on follow-up messages (default false).")
            ],
            required: ["thread_id"]
        ),
        tool(
            "inbox_digest",
            "Unread snapshot of local Inbox: needsReply, agingUnreadIDs (>7d subset of needsReply), topSenders, snoozed count, and freshness. Read-only.",
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("Max unread items to sample (default 20).")
            ]
        ),
        tool(
            "list_contacts",
            "Frequent recipients from local Sent mail.",
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("Max contacts (default 20).")
            ]
        ),
        tool(
            "suggest_recipients",
            "Filter frequent Sent contacts by name or address fragment.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Substring to match."),
                "limit": numberProp("Max suggestions (default 8).")
            ]
        ),
        tool(
            "list_drafts",
            "List drafts in the mailbox. Does not send.",
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("Max drafts (default 20).")
            ]
        ),
        tool(
            "update_draft",
            "Replace an existing draft. Does not send.",
            [
                "account_id": stringProp("Account UUID or email."),
                "draft_id": stringProp("Draft id from list_drafts."),
                "to": arrayProp("Recipient addresses."),
                "cc": arrayProp("CC addresses."),
                "bcc": arrayProp("BCC addresses."),
                "subject": stringProp("Subject."),
                "body": stringProp("Plain-text body.")
            ],
            required: ["draft_id", "to", "subject", "body"]
        ),
        tool(
            "delete_draft",
            "Delete a draft. Does not notify anyone.",
            [
                "account_id": stringProp("Account UUID or email."),
                "draft_id": stringProp("Draft id from list_drafts.")
            ],
            required: ["draft_id"]
        ),
        tool(
            "file_message",
            "Move a message to a folder and/or change labels. Nobody else is notified.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or provider id."),
                "folder": stringProp("Destination folder name."),
                "add_labels": arrayProp("Labels to add."),
                "remove_labels": arrayProp("Labels to remove.")
            ],
            required: ["message_id"]
        ),
        tool(
            "file_search",
            "Move/label all matches for a search into a folder (creates folder if needed; mailbox=all copies/labels in Gmail All Mail). Empty query refused.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Required search query."),
                "folder": stringProp("Destination folder, e.g. Receipts/Orders."),
                "mailbox": stringProp("Source folder (default INBOX): spam, trash, everywhere, all, or folder name."),
                "limit": numberProp("Max messages to file this call.")
            ],
            required: ["query", "folder"]
        ),
        tool(
            "snooze_message",
            "Hide a message from inbox_digest until a time (local only).",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or provider id."),
                "until": stringProp("ISO-8601 or +12h / +3d / +1w (default +1d).")
            ],
            required: ["message_id"]
        ),
        tool(
            "reply_message",
            "Reply to a message (requires send mode).",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Message to reply to."),
                "body": stringProp("Reply text."),
                "reply_all": stringProp("true to include original To/Cc.")
            ],
            required: ["message_id", "body"]
        ),
        tool(
            "import_imap_file",
            "Import IMAP email/app-password pairs from a local text file (skips existing addresses).",
            [
                "path": stringProp("Absolute path to local text file.")
            ],
            required: ["path"]
        ),
        tool(
            "forward_message",
            "Forward a message (requires send mode).",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Message to forward."),
                "to": arrayProp("New recipients."),
                "body": stringProp("Optional note above forwarded mail.")
            ],
            required: ["message_id", "to"]
        )
    ]

    /// Limits heavy MCP SQLite queries so bursts queue asynchronously instead of saturating Swift's cooperative pool.
    private static let mcpSearchGate = MailConcurrencyGate(limit: 2)
    /// Separate permits for fast single-item MCP reads (`get_message`, `list_folders`, `list_tags`, etc.)
    /// so they never stall behind heavy multi-account searches.
    private static let mcpFastReadGate = MailConcurrencyGate(limit: 2)
    /// Executes blocking SQLite / `.eml` work off Swift's fixed-size cooperative thread pool.
    private static let mcpReadQueue = DispatchQueue(
        label: "com.mailmcp.mcp.read",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static func runMCPRead<T: Sendable>(
        gate: MailConcurrencyGate,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        return try await gate.withPermit {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                mcpReadQueue.async {
                    do {
                        let value = try MailboxCacheStore.$currentReadLane.withValue(.background) {
                            try work()
                        }
                        continuation.resume(returning: value)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    static func call(name: String, arguments: [String: Any]) async throws -> String {
        let isUnlocked = await MainActor.run { AppState.shared.isUnlocked }
        guard isUnlocked else {
            throw MailMCPError.vaultLocked
        }
        if !ToolGateStore.isEnabled(name) {
            throw MailMCPError.safetyDenied("Tool \(name) is disabled in MailMCP → Settings → MCP.")
        }

        switch name {
        case "list_accounts":
            let rows = await MainActor.run {
                let state = AppState.shared
                return state.accounts.map {
                    MCPResponseFormatter.AccountInput(
                        id: $0.id,
                        email: $0.email,
                        provider: $0.provider.rawValue,
                        displayName: $0.displayName,
                        lastError: $0.lastError,
                        vaultID: state.vaultID(for: $0)?.uuidString ?? "",
                        vaultName: state.vaultName(for: $0)
                    )
                }
            }
            return try MCPResponseFormatter.formatAccounts(rows)

        case "list_folders":
            let accountRef = string(arguments["account_id"])
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let (folders, freshness) = try await runMCPRead(gate: mcpFastReadGate) {
                let folders = MailboxCacheStore.shared.cachedFolders(accountID: account.id)
                    .map { MailFolderCount(name: $0.name, messages: $0.messages, unseen: $0.unseen, selectable: $0.selectable, remoteID: $0.remoteID) }
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return (folders, freshness)
            }
            return try MCPResponseFormatter.formatFolders(account: account.email, folders: folders, freshness: freshness)

        case "probe_accounts":
            return try await probeAccounts(arguments: arguments)

        case "search_messages":
            return try await searchMessages(arguments: arguments)

        case "sync_accounts":
            return try await syncAccounts(arguments: arguments)

        case "tag_messages":
            return try await tagMessages(arguments: arguments)

        case "list_tags":
            let accountRef = string(arguments["account_id"]).flatMap { $0.isEmpty ? nil : $0 }
            let account: MailAccount? = try await MainActor.run {
                try accountRef.map { try AppState.shared.resolveAccount(idOrEmail: $0) }
            }
            let tags = try await runMCPRead(gate: mcpFastReadGate) {
                MailboxCacheStore.shared.tagList(accountID: account?.id)
            }
            return try MCPResponseFormatter.formatTags(account: account?.email, tags: tags)

        case "get_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let includeHTML = bool(arguments["include_html"])
            let (account, mail, cacheActive) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                let active = state.settings(for: account).cachePolicy.effective(for: account).cacheActive
                return (account, try state.provider(for: account), active)
            }
            if cacheActive, let cached = try await runMCPRead(gate: mcpFastReadGate, { () -> MailMessage? in
                guard var msg = MailboxCacheStore.shared.getMessage(accountID: account.id, id: id) else { return nil }
                msg.tags = MailboxCacheStore.shared.tagsByMessage(accountID: account.id, ids: [msg.id])[msg.id]
                return msg
            }) {
                return try MCPResponseFormatter.formatMessage(cached, includeHTML: includeHTML)
            }
            var message = try await MailboxCacheStore.$currentReadLane.withValue(.background) {
                try await mail.getMessage(id: id)
            }
            let messageID = message.id
            message.tags = try await runMCPRead(gate: mcpFastReadGate) {
                MailboxCacheStore.shared.tagsByMessage(accountID: account.id, ids: [messageID])[messageID]
            }
            return try MCPResponseFormatter.formatMessage(message, includeHTML: includeHTML)

        case "list_threads":
            let accountRef = string(arguments["account_id"])
            let query = string(arguments["query"]) ?? ""
            let mailbox = string(arguments["mailbox"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = int(arguments["limit"])
            let cursor = try LocalCursor.threadPosition(string(arguments["cursor"]))
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let result = try await runMCPRead(gate: mcpSearchGate) {
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return try LocalMailSearch.threads(account: account, freshness: freshness, query: query, mailbox: mailbox, limit: limit, cursor: cursor)
            }
            return try MCPResponseFormatter.formatThreads(result)

        case "modify_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            guard let actionRaw = string(arguments["action"]), let action = MailModifyAction(rawValue: actionRaw) else {
                throw MailMCPError.invalidInput("action must be archive, trash, markRead, markUnread, star, unstar, addLabel, or removeLabel")
            }
            let accountRef = string(arguments["account_id"])
            let label = string(arguments["label"])
            let (account, mail) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return (account, try state.provider(for: account))
            }
            try await mail.modify(id: id, action: action, label: label)
            var payload: [String: Any] = ["status": "ok", "action": actionRaw, "message_id": id]
            // Archive and trash move IMAP mail, which changes its location-aware id.
            if action != .archive && action != .trash {
                payload["link"] = MessageLink(accountID: account.id, messageID: id).url.absoluteString
            }
            return try encode(payload)

        case "create_draft":
            let accountRef = string(arguments["account_id"])
            let to = strings(arguments["to"])
            let cc = strings(arguments["cc"])
            let bcc = strings(arguments["bcc"])
            let subject = string(arguments["subject"]) ?? ""
            let body = string(arguments["body"]) ?? ""
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return try state.provider(for: account)
            }
            let id = try await mail.createDraft(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
            return try encode(["status": "drafted", "id": id])

        case "send_message":
            let accountRef = string(arguments["account_id"])
            let account = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.send, for: account)
                return account
            }
            return try await enqueueOrSend(
                account: account,
                to: strings(arguments["to"]),
                cc: strings(arguments["cc"]),
                bcc: strings(arguments["bcc"]),
                subject: string(arguments["subject"]) ?? "",
                body: string(arguments["body"]) ?? "",
                extraHeaders: [:]
            )

        case "get_attachment":
            guard let messageID = string(arguments["message_id"]), let attachmentID = string(arguments["attachment_id"]) else {
                throw MailMCPError.invalidInput("message_id and attachment_id are required")
            }
            let accountRef = string(arguments["account_id"])
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return try state.provider(for: account)
            }
            return try encode(try await mail.getAttachment(messageID: messageID, attachmentID: attachmentID))

        case "list_pending_sends":
            let pending = await MainActor.run { AppState.shared.pendingSends }
            return try encode(pending)

        case "get_thread":
            return try await getThread(arguments: arguments)

        case "inbox_digest":
            let accountRef = string(arguments["account_id"])
            let limit = LocalMailSearch.clampLimit(int(arguments["limit"]))
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let digest = try await runMCPRead(gate: mcpSearchGate) {
                let snoozedIDs = Set(SnoozeStore.active(accountID: account.id).map(\.messageID))
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return LocalMailSearch.digest(account: account, limit: limit, snoozed: snoozedIDs, freshness: freshness)
            }
            return try MCPResponseFormatter.formatDigest(digest, accountID: account.id)

        case "list_contacts":
            let accountRef = string(arguments["account_id"])
            let limit = LocalMailSearch.clampLimit(int(arguments["limit"]))
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let (contacts, freshness) = try await runMCPRead(gate: mcpFastReadGate) {
                let contacts = MailboxCacheStore.shared.frequentContacts(
                    accountID: account.id,
                    accountEmail: account.email,
                    limit: limit
                )
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return (contacts, freshness)
            }
            return try MCPResponseFormatter.formatContacts(account: account.email, contacts: contacts, freshness: freshness)

        case "suggest_recipients":
            let accountRef = string(arguments["account_id"])
            let query = (string(arguments["query"]) ?? "").lowercased()
            let limit = int(arguments["limit"]) ?? 8
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let (contacts, freshness) = try await runMCPRead(gate: mcpFastReadGate) {
                let contacts = MailboxCacheStore.shared.frequentContacts(accountID: account.id, accountEmail: account.email, limit: 40)
                let filtered = query.isEmpty ? contacts : contacts.filter {
                    $0.address.lowercased().contains(query) || $0.name.lowercased().contains(query)
                }
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return (Array(filtered.prefix(limit)), freshness)
            }
            return try MCPResponseFormatter.formatContacts(account: account.email, contacts: contacts, freshness: freshness)

        case "list_drafts":
            let accountRef = string(arguments["account_id"])
            let limit = int(arguments["limit"]) ?? 20
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return try state.provider(for: account)
            }
            return try encode(try await mail.listDrafts(limit: limit))

        case "update_draft":
            guard let draftID = string(arguments["draft_id"]) else {
                throw MailMCPError.invalidInput("draft_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let to = strings(arguments["to"])
            let cc = strings(arguments["cc"])
            let bcc = strings(arguments["bcc"])
            let subject = string(arguments["subject"]) ?? ""
            let body = string(arguments["body"]) ?? ""
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return try state.provider(for: account)
            }
            let id = try await mail.updateDraft(id: draftID, to: to, cc: cc, bcc: bcc, subject: subject, body: body)
            return try encode(["status": "updated", "id": id])

        case "delete_draft":
            guard let draftID = string(arguments["draft_id"]) else {
                throw MailMCPError.invalidInput("draft_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return try state.provider(for: account)
            }
            try await mail.deleteDraft(id: draftID)
            return try encode(["status": "deleted", "id": draftID])

        case "file_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let folder = string(arguments["folder"])
            let addLabels = strings(arguments["add_labels"])
            let removeLabels = strings(arguments["remove_labels"])
            let mail = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return try state.provider(for: account)
            }
            try await mail.fileMessage(id: id, folder: folder, addLabels: addLabels, removeLabels: removeLabels)
            return try encode(["status": "filed", "message_id": id])

        case "file_search":
            guard let query = string(arguments["query"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                throw MailMCPError.invalidInput("query is required; refusing to file the entire mailbox")
            }
            guard let folder = string(arguments["folder"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !folder.isEmpty else {
                throw MailMCPError.invalidInput("folder is required")
            }
            let accountRef = string(arguments["account_id"])
            let mailbox = string(arguments["mailbox"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let limit = int(arguments["limit"])
            let (account, mail) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return (account, try state.provider(for: account))
            }
            let filed = try await mail.fileMatching(query: query, folder: folder, mailbox: mailbox, limit: limit)
            var payload: [String: Any] = [
                "status": "filed",
                "account": account.email,
                "query": query,
                "folder": folder,
                "mailbox": mailbox ?? "INBOX",
                "filed": filed
            ]
            if let limit { payload["limit"] = limit }
            return try encode(payload)

        case "snooze_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let until = parseUntil(string(arguments["until"]))
            let (account, mail) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.drafts, for: account)
                return (account, try? state.provider(for: account))
            }
            var subject = id
            if let mail, let message = try? await mail.getMessage(id: id) {
                subject = message.subject
            }
            SnoozeStore.snooze(accountID: account.id, messageID: id, until: until, subject: subject)
            return try encode([
                "status": "snoozed",
                "message_id": id,
                "until": ISO8601DateFormatter().string(from: until),
                "link": MessageLink(accountID: account.id, messageID: id).url.absoluteString
            ])

        case "reply_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let accountRef = string(arguments["account_id"])
            let replyAll = bool(arguments["reply_all"])
            let body = string(arguments["body"]) ?? ""
            let (account, mail) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.send, for: account)
                return (account, try state.provider(for: account))
            }
            let original = try await mail.getMessage(id: id)
            let composed = MailCompose.reply(to: original, accountEmail: account.email, body: body, replyAll: replyAll)
            return try await enqueueOrSend(
                account: account,
                to: composed.to,
                cc: composed.cc,
                bcc: [],
                subject: composed.subject,
                body: composed.body,
                extraHeaders: composed.headers
            )

        case "forward_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let to = strings(arguments["to"])
            guard !to.isEmpty else { throw MailMCPError.invalidInput("to is required") }
            let accountRef = string(arguments["account_id"])
            let body = string(arguments["body"]) ?? ""
            let (account, mail) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                try state.assertSafety(.send, for: account)
                return (account, try state.provider(for: account))
            }
            let original = try await mail.getMessage(id: id)
            let composed = MailCompose.forward(original: original, to: to, body: body)
            return try await enqueueOrSend(
                account: account,
                to: to,
                cc: [],
                bcc: [],
                subject: composed.subject,
                body: composed.body,
                extraHeaders: [:]
            )

        case "confirm_send":
            guard let raw = string(arguments["pending_id"]), let id = UUID(uuidString: raw) else {
                throw MailMCPError.invalidInput("pending_id must be a UUID")
            }
            let pending = try await MainActor.run {
                let state = AppState.shared
                guard let pending = state.pendingSends.first(where: { $0.id == id }) else {
                    throw MailMCPError.invalidInput("No pending send with that id")
                }
                let account = try state.resolveAccount(idOrEmail: pending.accountID.uuidString)
                try state.assertSafety(.send, for: account)
                return pending
            }
            let result = try await AppState.shared.confirmPendingSend(pending)
            return try encode(["status": "sent", "id": result])

        case "import_imap_file":
            guard let path = string(arguments["path"])?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
                throw MailMCPError.invalidInput("path is required")
            }
            let result = try await MainActor.run {
                try AppState.shared.importIMAPAccounts(fromFile: URL(fileURLWithPath: path))
            }
            return try encode([
                "added": result.added,
                "replaced": result.replaced,
                "skipped": result.skipped,
                "errors": result.errors,
                "added_count": result.added.count,
                "skipped_count": result.skipped.count
            ])

        default:
            throw MailMCPError.invalidInput("Unknown tool: \(name)")
        }
    }

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any], required: [String] = []) -> [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": [
                "type": "object",
                "properties": properties,
                "required": required
            ]
        ]
    }

    private static func stringProp(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static func numberProp(_ description: String) -> [String: Any] {
        ["type": "number", "description": description]
    }

    private static func boolProp(_ description: String) -> [String: Any] {
        ["type": "boolean", "description": description]
    }

    private static func arrayProp(_ description: String) -> [String: Any] {
        ["type": "array", "description": description, "items": ["type": "string"]]
    }

    private static func enumProp(_ description: String) -> [String: Any] {
        [
            "type": "string",
            "description": description,
            "enum": ["archive", "trash", "markRead", "markUnread", "star", "unstar", "addLabel", "removeLabel"]
        ]
    }

    private static func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? CustomStringConvertible, !(value is NSNull) {
            let text = String(describing: value)
            return text == "<null>" ? nil : text
        }
        return nil
    }

    private static func bool(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? String {
            return ["true", "1", "yes"].contains(value.lowercased())
        }
        return false
    }

    private static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func strings(_ value: Any?) -> [String] {
        if let value = value as? [String] { return value }
        if let value = value as? String { return value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
        if let value = value as? [Any] {
            return value.compactMap { string($0) }
        }
        return []
    }

    private struct TagAccountResult: Encodable {
        var account: String
        var messages: Int
        var conversations: Int
        var matched: Int?
        var notFound: [String]?
    }

    private struct TagResult: Encodable {
        var status: String
        var added: [String]
        var removed: [String]
        var accounts: [TagAccountResult]
        var tags: [TagSummary]
        var note: String?
    }

    private static let tagQueryCap = 5000

    private static func tagMessages(arguments: [String: Any]) async throws -> String {
        let add = try strings(arguments["add"]).map(TagName.validated)
        let remove = try strings(arguments["remove"]).map(TagName.validated)
        let color = try TagColor.parse(string(arguments["color"]))
        guard !add.isEmpty || !remove.isEmpty else {
            throw MailMCPError.invalidInput("Pass tag names in add or remove.")
        }
        let messageIDs = strings(arguments["message_ids"])
        let threadIDs = strings(arguments["thread_ids"])
        let query = string(arguments["query"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let store = MailboxCacheStore.shared
        var results: [TagAccountResult] = []
        var note: String?

        if !messageIDs.isEmpty || !threadIDs.isEmpty {
            let accountRef = string(arguments["account_id"])
            let account = try await MainActor.run {
                try AppState.shared.resolveAccount(idOrEmail: accountRef)
            }
            let change = try await runMCPRead(gate: mcpFastReadGate) {
                store.applyTags(accountID: account.id, messageIDs: messageIDs, threadIDs: threadIDs, add: add, remove: remove, color: color, source: "agent")
            }
            results.append(TagAccountResult(
                account: account.email,
                messages: change.messages,
                conversations: change.conversations,
                notFound: change.notFound.isEmpty ? nil : change.notFound
            ))
            if !change.notFound.isEmpty {
                note = "Ids in notFound aren't in the local copy; use ids from search_messages, list_threads or get_thread (after sync_accounts for new mail)."
            }
        } else if arguments["query"] != nil {
            guard !query.isEmpty else {
                throw MailMCPError.invalidInput("An empty query would tag every message; pass a query that selects the mail to tag.")
            }
            let ids = accountIDs(arguments)
            let accounts = try await MainActor.run {
                try AppState.shared.resolveAccounts(ids: ids)
            }
            let mailbox = string(arguments["mailbox"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var capped = false
            for account in accounts {
                let found = try await runMCPRead(gate: mcpSearchGate) {
                    try LocalMailSearch.allMatches(account: account, query: query, mailbox: mailbox, cap: tagQueryCap)
                }
                guard !found.ids.isEmpty else { continue }
                capped = capped || found.total > found.ids.count
                let change = try await runMCPRead(gate: mcpFastReadGate) {
                    store.applyTags(accountID: account.id, messageIDs: found.ids, threadIDs: [], add: add, remove: remove, color: color, source: "agent")
                }
                results.append(TagAccountResult(account: account.email, messages: change.messages, conversations: 0, matched: found.total))
            }
            if capped {
                note = "Only the newest \(tagQueryCap) matches per account were changed; narrow the query and call again for the rest."
            } else if results.isEmpty {
                note = "No local matches, so nothing changed."
            }
        } else if color != nil, remove.isEmpty {
            try await runMCPRead(gate: mcpFastReadGate) {
                for name in add { store.setTagColor(name, color: color) }
            }
        } else {
            throw MailMCPError.invalidInput("Pass message_ids, thread_ids or query to say which mail to tag.")
        }

        let touched = Set((add + remove).map(TagName.key))
        let updatedTags = try await runMCPRead(gate: mcpFastReadGate) {
            store.tagList().filter { touched.contains($0.id) }
        }
        return try encode(TagResult(
            status: "ok",
            added: add,
            removed: remove,
            accounts: results,
            tags: updatedTags,
            note: note
        ))
    }

    private static func accountIDs(_ arguments: [String: Any]) -> [String] {
        var ids = strings(arguments["account_ids"])
        if let one = string(arguments["account_id"])?.trimmingCharacters(in: .whitespacesAndNewlines), !one.isEmpty {
            ids.append(contentsOf: one.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        }
        return ids.filter { !$0.isEmpty }
    }

    private static func searchMessages(arguments: [String: Any]) async throws -> String {
        let ids = accountIDs(arguments)
        let includeAllAccounts = bool(arguments["include_all_accounts"])
        let freshSince = try parseFreshSince(string(arguments["fresh_since"]))
        let request = LocalSearchRequest(
            query: string(arguments["query"]) ?? "",
            mailbox: string(arguments["mailbox"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            after: MailSearchQuery.parseDate(string(arguments["after"]) ?? ""),
            before: MailSearchQuery.parseDate(string(arguments["before"]) ?? ""),
            limit: int(arguments["limit"]),
            cursor: try LocalCursor.messagePosition(string(arguments["cursor"]))
        )
        let (scopedSnapshots, ambiguousEmails) = try await MainActor.run {
            let state = AppState.shared
            let accounts = try state.resolveAccounts(ids: ids)
            let exposed = (try? state.resolveAccounts(ids: [])) ?? accounts
            let counts = Dictionary(grouping: exposed, by: { $0.email.lowercased() }).mapValues(\.count)
            let ambiguous = Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
            let snaps = accounts.map { (account: $0, freshness: MailboxFreshness.memorySnapshot($0, state: state)) }
            return (snaps, ambiguous)
        }
        let result = try await runMCPRead(gate: mcpSearchGate) {
            let scoped = scopedSnapshots.map {
                (account: $0.account, freshness: $0.freshness.withSyncedAt(accountID: $0.account.id))
            }
            return try LocalMailSearch.search(accounts: scoped, request: request)
        }
        return try MCPResponseFormatter.formatSearch(
            result,
            includeAllAccounts: includeAllAccounts,
            freshSince: freshSince,
            ambiguousEmails: ambiguousEmails
        )
    }

    static func parseFreshSince(_ raw: String?, now: Date = Date()) throws -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }

        // 1. Complete ISO-8601 timestamp with timezone offset (with or without fractional seconds).
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFrac.date(from: trimmed) {
            return date
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) {
            return date
        }

        // 2. Exact date-only YYYY-MM-DD (UTC midnight) — only when the entire string is a calendar date.
        if trimmed.count == 10, trimmed.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            let isoDateOnly = ISO8601DateFormatter()
            isoDateOnly.formatOptions = [.withFullDate, .withDashSeparatorInDate]
            if let date = isoDateOnly.date(from: trimmed) {
                return date
            }
        }

        // 3. Relative duration (e.g. 30m, 24h, 7d, 2w; optional leading "-").
        let lower = trimmed.lowercased()
        let cleaned = lower.hasPrefix("-") ? String(lower.dropFirst()) : lower
        if cleaned.range(of: #"^\d+(?:\.\d+)?[mhdw]$"#, options: .regularExpression) != nil,
           let amount = Double(cleaned.dropLast()), amount > 0 {
            switch cleaned.last {
            case "m": return now.addingTimeInterval(-amount * 60)
            case "h": return now.addingTimeInterval(-amount * 3600)
            case "d": return now.addingTimeInterval(-amount * 24 * 3600)
            case "w": return now.addingTimeInterval(-amount * 7 * 24 * 3600)
            default: break
            }
        }

        throw MailMCPError.invalidInput("Invalid fresh_since '\(trimmed)'. Pass an ISO-8601 timestamp (e.g. 2026-12-29T01:10:00Z), YYYY-MM-DD, or a relative duration (e.g. 30m, 24h, 7d, 2w).")
    }

    private static func getThread(arguments: [String: Any]) async throws -> String {
        guard let threadID = string(arguments["thread_id"])?.trimmingCharacters(in: .whitespacesAndNewlines), !threadID.isEmpty else {
            throw MailMCPError.invalidInput("thread_id is required")
        }
        let accountRef = string(arguments["account_id"])
        let includeHTML = bool(arguments["include_html"])
        let includeQuotes = bool(arguments["include_quotes"])
        let limit = LocalMailSearch.clampLimit(int(arguments["limit"]))
        let skip = try LocalCursor.olderThan(string(arguments["cursor"]))
        let (account, snapshot, mail, cacheActive) = try await MainActor.run {
            let state = AppState.shared
            let account = try state.resolveAccount(idOrEmail: accountRef)
            let active = state.settings(for: account).cachePolicy.effective(for: account).cacheActive
            return (account, MailboxFreshness.memorySnapshot(account, state: state), try state.provider(for: account), active)
        }
        let (freshness, found) = try await runMCPRead(gate: mcpFastReadGate) {
            (snapshot.withSyncedAt(accountID: account.id), LocalMailSearch.threadMembers(account: account, id: threadID))
        }
        guard !found.members.isEmpty else {
            throw MailMCPError.invalidInput("No conversation \(threadID) in the local copy of \(account.email). Use an id from list_threads or search_messages; for mail that arrived since the last sync, call sync_accounts first.")
        }
        let page = LocalMailSearch.threadSlice(found.members, skipNewest: skip, limit: limit)
        var messages: [MailMessage] = []
        var unavailable: [String] = []
        for summary in page.slice {
            if cacheActive, let cached = try? await runMCPRead(gate: mcpFastReadGate, {
                MailboxCacheStore.shared.getMessage(accountID: account.id, id: summary.id)
            }) {
                messages.append(cached)
            } else if let message = try? await MailboxCacheStore.$currentReadLane.withValue(.background, operation: {
                try await mail.getMessage(id: summary.id)
            }) {
                messages.append(message)
            } else {
                unavailable.append(summary.id)
            }
        }
        let fetchedIDs = messages.map(\.id)
        let tags = try await runMCPRead(gate: mcpFastReadGate) {
            MailboxCacheStore.shared.tagsByMessage(accountID: account.id, ids: fetchedIDs)
        }
        for index in messages.indices {
            messages[index].tags = tags[messages[index].id]
        }
        let returned = skip + page.slice.count
        let response = LocalThreadResponse(
            account: account.email,
            accountID: account.id.uuidString,
            threadID: found.key,
            total: found.members.count,
            returned: messages.count,
            hasOlder: page.hasOlder,
            nextCursor: page.hasOlder ? LocalCursor.encode(olderThan: returned) : nil,
            messages: messages,
            unavailable: unavailable,
            freshness: freshness,
            note: page.hasOlder
                ? "Oldest first. \(found.members.count - returned) earlier messages; pass nextCursor for them."
                : "Oldest first. This is the start of the conversation."
        )
        return try MCPResponseFormatter.formatThread(
            response,
            includeHTML: includeHTML,
            includeQuotes: includeQuotes
        )
    }

    private static let maxSyncWait = 120.0

    private static func syncAccounts(arguments: [String: Any]) async throws -> String {
        let requestedIDs = accountIDs(arguments)
        let wait = min(max(Double(int(arguments["wait_seconds"]) ?? 0), 0), maxSyncWait)
        let (accounts, outcomes) = try await MainActor.run {
            let state = AppState.shared
            let accounts = try state.resolveAccounts(ids: requestedIDs)
            return (accounts, state.queueMailboxSync(accounts))
        }
        let ids = accounts.map(\.id)
        let started = Date()
        while wait > 0, await MainActor.run(body: { AppState.shared.isSyncPending(ids) }), Date().timeIntervalSince(started) < wait {
            try await Task.sleep(for: .milliseconds(500))
        }
        let (running, snapshots) = await MainActor.run {
            let state = AppState.shared
            let running = state.isSyncPending(ids)
            let snaps = accounts.map { ($0, MailboxFreshness.memorySnapshot($0, state: state)) }
            return (running, snaps)
        }
        let note: String
        if !running {
            note = "Finished. An account with freshness.syncIssue set stopped short; its stored mail is as of that point."
        } else if wait > 0 {
            note = "Still syncing after \(Int(wait)) s; it continues in MailMCP. Reads now return what is stored so far; check freshness.syncState later."
        } else {
            note = "Started; the syncs run in MailMCP. Pass wait_seconds to wait for them, or check freshness.syncState in later results."
        }
        let rows = try await runMCPRead(gate: mcpFastReadGate) {
            snapshots.map { account, snapshot in
                SyncRequestRow(
                    account: account.email,
                    accountID: account.id.uuidString,
                    request: (outcomes[account.id] ?? .alreadyQueued).rawValue,
                    freshness: MCPResponseFormatter.CompactFreshness(
                        snapshot.withSyncedAt(accountID: account.id),
                        alwaysIncludeState: true
                    )
                )
            }
        }
        return try encode(SyncRequestResult(
            status: running ? "running" : "finished",
            waitedSeconds: Int(Date().timeIntervalSince(started).rounded()),
            accounts: rows,
            note: note
        ))
    }

    private struct SyncRequestRow: Encodable, Sendable {
        var account: String
        var accountID: String
        var request: String
        var freshness: MCPResponseFormatter.CompactFreshness
    }

    private struct SyncRequestResult: Encodable {
        var status: String
        var waitedSeconds: Int
        var accounts: [SyncRequestRow]
        var note: String
    }

    private static func probeAccounts(arguments: [String: Any]) async throws -> String {
        let requestedIDs = accountIDs(arguments)
        let accounts = try await MainActor.run {
            try AppState.shared.resolveAccounts(ids: requestedIDs)
        }
        let timeout = Double(int(arguments["timeout_seconds"]) ?? Int(MailDeadline.probeDefault))
        let gate = MailConcurrencyGate(limit: MailDeadline.accountConcurrency)
        var rows: [AccountProbe] = []
        await withTaskGroup(of: AccountProbe.self) { group in
            for account in accounts {
                group.addTask {
                    let started = Date()
                    do {
                        return try await gate.withPermit {
                            try await MailDeadline.withTimeout(seconds: timeout) {
                                let mail = try await MainActor.run { try AppState.shared.provider(for: account) }
                                let ping = try await mail.testConnection()
                                let resolved = try await mail.resolveMailboxes(["inbox", "spam", "trash"])
                                let nonEmptyFolders = resolved.filter { !$0.name.isEmpty }
                                return AccountProbe(
                                    account: account.email,
                                    accountID: account.id.uuidString,
                                    provider: account.provider.rawValue,
                                    status: "ok",
                                    ping: ping,
                                    folders: nonEmptyFolders.isEmpty ? nil : nonEmptyFolders,
                                    error: nil,
                                    elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
                                )
                            }
                        }
                    } catch {
                        return AccountProbe(
                            account: account.email,
                            accountID: account.id.uuidString,
                            provider: account.provider.rawValue,
                            status: "error",
                            ping: nil,
                            folders: nil,
                            error: error.localizedDescription,
                            elapsedMs: Int(Date().timeIntervalSince(started) * 1000)
                        )
                    }
                }
            }
            for await row in group {
                rows.append(row)
            }
        }
        rows.sort { $0.account.localizedCaseInsensitiveCompare($1.account) == .orderedAscending }
        return try encode(
            AccountProbeResult(
                status: rows.contains(where: { $0.status != "ok" }) ? (rows.contains(where: { $0.status == "ok" }) ? "partial" : "error") : "ok",
                accounts: rows
            )
        )
    }

    private struct AccountProbe: Encodable, Sendable {
        var account: String
        var accountID: String
        var provider: String
        var status: String
        var ping: String?
        var folders: [ResolvedMailbox]?
        var error: String?
        var elapsedMs: Int
    }

    private struct AccountProbeResult: Encodable {
        var status: String
        var accounts: [AccountProbe]
    }

    private static func makeEncoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        try MCPResponseFormatter.encode(value)
    }

    private static func encode(_ value: Any) throws -> String {
        try MCPResponseFormatter.encodeJSONObject(value)
    }

    /// Encodes `value` with a `link` on every message in it, so an agent can cite mail the user opens with one click.
    static func encodeLinked<T: Encodable>(_ value: T) throws -> String {
        let object = try JSONSerialization.jsonObject(with: makeEncoder(pretty: false).encode(value))
        return try encode(addingMessageLinks(object))
    }

    /// A message is any object with `id`, `accountID`, `from` and `subject` (MailSummary, MailMessage); threads and drafts are not.
    private static func addingMessageLinks(_ value: Any) -> Any {
        if let array = value as? [Any] {
            return array.map(addingMessageLinks)
        }
        guard var object = value as? [String: Any] else { return value }
        for (key, child) in object {
            object[key] = addingMessageLinks(child)
        }
        if object["link"] == nil, object["from"] != nil, object["subject"] != nil,
           let id = object["id"] as? String, !id.isEmpty,
           let accountID = (object["accountID"] as? String).flatMap(UUID.init(uuidString:)) {
            object["link"] = MessageLink(accountID: accountID, messageID: id).url.absoluteString
        }
        return object
    }

    static let linkHint = "Each message includes `link`, a mailmcp:// URL that opens it in the MailMCP app. When you mention a message to the user, give its subject followed by the link in inline code so they can copy it; do not use Markdown link syntax."

    private static func enqueueOrSend(
        account: MailAccount,
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        body: String,
        extraHeaders: [String: String]
    ) async throws -> String {
        let pending = PendingSend(
            accountID: account.id,
            accountEmail: account.email,
            to: to,
            cc: cc,
            bcc: bcc,
            subject: subject,
            body: body,
            extraHeaders: extraHeaders
        )
        let queuedOrProvider: (queued: Bool, provider: (any MailProviding)?) = try await MainActor.run {
            let state = AppState.shared
            if state.settings(for: account).confirmBeforeSend {
                state.enqueueSend(pending)
                return (true, nil)
            }
            return (false, try state.provider(for: account))
        }
        if queuedOrProvider.queued {
            return try encode([
                "status": "pending_confirmation",
                "pending_id": pending.id.uuidString,
                "message": "Confirm this send in the MailMCP app or call confirm_send after the user explicitly confirms."
            ])
        }
        guard let mail = queuedOrProvider.provider else {
            throw MailMCPError.invalidInput("No provider available for \(account.email)")
        }
        let id = try await mail.send(
            to: pending.to,
            cc: pending.cc,
            bcc: pending.bcc,
            subject: pending.subject,
            body: pending.body,
            extraHeaders: pending.extraHeaders
        )
        return try encode(["status": "sent", "id": id])
    }

    private static func parseUntil(_ raw: String?) -> Date {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty { return Date().addingTimeInterval(24 * 3600) }
        if let date = ISO8601DateFormatter().date(from: value) { return date }
        if value.hasPrefix("+"), value.count >= 3, let amount = Double(value.dropFirst().dropLast()) {
            let unit = value.last
            switch unit {
            case "h": return Date().addingTimeInterval(amount * 3600)
            case "w": return Date().addingTimeInterval(amount * 7 * 24 * 3600)
            default: return Date().addingTimeInterval(amount * 24 * 3600)
            }
        }
        return Date().addingTimeInterval(24 * 3600)
    }
}
