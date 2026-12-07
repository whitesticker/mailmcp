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
            "List mailboxes in the active vault, or all unlocked vaults if that setting is on. Each row includes vault_id and vault_name.",
            [:]
        ),
        tool(
            "search_messages",
            "Search the local copy of mail across accounts, including Spam/Junk and Trash/Deleted Items (mailbox=everywhere, the default). query takes Gmail search syntax, e.g. `from:amazon has:attachment newer_than:30d`, `\"order confirmation\" -in:trash`, `tag:receipts is:unread` (full operator list under query). Never contacts a mail server, so results are as current as each account's last sync: every entry in accounts has freshness.syncedAt (when its last complete sync finished), freshness.syncState, and complete (whether the searched folders are completely stored). If that is too old for the question, call sync_accounts, then search again. Newest first, one entry per message, limit per page (default 20, max 100); total is how many match, and nextCursor fetches the next page. status is ok, partial (matches, but some folders aren't completely stored yet), incomplete (no matches, and some folders aren't completely stored yet), or no_matches. Does not mark messages read. " + linkHint,
            [
                "account_id": stringProp("Account UUID or email. Repeat as comma-separated values, or omit to search every connected account."),
                "account_ids": arrayProp("Optional list of account UUIDs or emails. Combined with account_id."),
                "query": stringProp("Gmail search syntax, answered from the local copy. Words must all match; put alternatives in one group to match any of them, e.g. `(flight trip itinerary) Tokyo` or `invoice OR receipt`; parentheses and braces always mean any-of, also after an operator: `from:(alice bob)`. \"quoted phrase\" matches words in order; - negates a word, phrase, operator or group (`-from:noreply -in:trash`). Matching is by exact word, not meaning, so list synonyms yourself; Chinese, Japanese and Korean words match as character sequences. Operators: from:, to: (also Cc/Bcc), cc:, bcc:, subject: (from:me / to:me mean the account itself); in:inbox / in:spam / in:trash / in:anywhere or a folder name (top-level in: picks the folders searched); label:name (a Gmail label or folder; spaces and slashes may be written as hyphens); is:unread, is:read, is:starred; has:attachment, filename:pdf, has:userlabels, has:nouserlabels; larger:5M, smaller:100K, size:; tag:name (local MailMCP tags, nested ones included; see list_tags); after:/before:/older:/newer: YYYY/MM/DD or YYYY-MM-DD; older_than:/newer_than: 3d, 2w, 6m, 1y; rfc822msgid:. Other Gmail operators (category:, list:, deliveredto:, is:important, AROUND) return an error naming the operator. has:attachment and filename: see only messages whose content is stored (freshness.bodiesSearchable)."),
                "mailbox": stringProp("Canonical folder: everywhere (default), spam, trash, inbox, all, or a folder name. Comma-separated lists are allowed."),
                "after": stringProp("Optional inclusive start date (YYYY-MM-DD or ISO-8601)."),
                "before": stringProp("Optional exclusive end date (YYYY-MM-DD or ISO-8601)."),
                "limit": numberProp("Messages per page (default 20, max 100)."),
                "cursor": stringProp("nextCursor from the previous page of the same search.")
            ]
        ),
        tool(
            "get_message",
            "Fetch a single message body, headers, and attachment metadata. Pass message_id exactly as returned by search_messages so Spam/Trash IMAP mail can be opened. Does not mark the message read. " + linkHint,
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or a provider message id.")
            ],
            required: ["message_id"]
        ),
        tool(
            "list_threads",
            "List conversations with a matching message from the local copy, newest first. Never contacts a mail server; freshness.syncedAt says how current the copy is. Pass a thread id to get_thread to read the conversation. limit per page (default 20, max 100); total is how many conversations match, and nextCursor fetches the next page.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Optional search, same syntax as search_messages."),
                "mailbox": stringProp("Folder to look in: inbox (default), everywhere, spam, trash, all, or a folder name."),
                "limit": numberProp("Conversations per page (default 20, max 100)."),
                "cursor": stringProp("nextCursor from the previous page.")
            ]
        ),
        tool(
            "modify_message",
            "Archive, trash, mark read/unread, or add/remove a label. Requires drafts/organize safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or a provider message id."),
                "action": enumProp("archive, trash, markRead, markUnread, star, unstar, addLabel, removeLabel"),
                "label": stringProp("Label/category for addLabel or removeLabel.")
            ],
            required: ["message_id", "action"]
        ),
        tool(
            "create_draft",
            "Create a draft. Requires drafts safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "to": arrayProp("Recipient email addresses."),
                "cc": arrayProp("CC addresses."),
                "bcc": arrayProp("BCC addresses."),
                "subject": stringProp("Subject."),
                "body": stringProp("Plain-text body.")
            ],
            required: ["to", "subject", "body"]
        ),
        tool(
            "send_message",
            "Send a message. Requires send safety mode. If confirm-before-send is on, this queues a pending send for confirmation in the MailMCP app.",
            [
                "account_id": stringProp("Account UUID or email."),
                "to": arrayProp("Recipient email addresses."),
                "cc": arrayProp("CC addresses."),
                "bcc": arrayProp("BCC addresses."),
                "subject": stringProp("Subject."),
                "body": stringProp("Plain-text body.")
            ],
            required: ["to", "subject", "body"]
        ),
        tool(
            "get_attachment",
            "Download one attachment as base64. Use ids from get_message. Pass the same location-aware message_id so Spam/Trash attachments resolve.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages or get_message."),
                "attachment_id": stringProp("Attachment id from get_message.")
            ],
            required: ["message_id", "attachment_id"]
        ),
        tool(
            "list_pending_sends",
            "List outbound messages waiting for in-app confirmation.",
            [:]
        ),
        tool(
            "list_folders",
            "List folders from the local copy, with message and unread counts as of the last sync. Never contacts a mail server; use probe_accounts for a live connection check.",
            [
                "account_id": stringProp("Account UUID or email. Optional if only one account exists.")
            ]
        ),
        tool(
            "probe_accounts",
            "Fast connection diagnostics: ping each selected account and resolve inbox, spam, and trash names. Does not STATUS every folder.",
            [
                "account_id": stringProp("Optional account UUID or email. Omit to probe every connected account."),
                "account_ids": arrayProp("Optional list of account UUIDs or emails."),
                "timeout_seconds": numberProp("Per-account deadline (default 8).")
            ]
        ),
        tool(
            "sync_accounts",
            "Sync accounts with their mail servers now so later reads see new mail. Omit account_id for every account. Returns right away with what happened to each account (queued, already_syncing, already_queued) and its freshness. With wait_seconds (max 120) it waits up to that long for the syncs to finish, then reports updated freshness. A sync keeps running in MailMCP after the call returns; later results show it in freshness.syncedAt and syncState. Downloads mail; changes nothing on the server.",
            [
                "account_id": stringProp("Account UUID or email. Repeat as comma-separated values, or omit for every connected account."),
                "account_ids": arrayProp("Optional list of account UUIDs or emails. Combined with account_id."),
                "wait_seconds": numberProp("Wait up to this many seconds for the syncs to finish (default 0, max 120).")
            ]
        ),
        tool(
            "tag_messages",
            "Add or remove local MailMCP tags. Tags are kept on this Mac only: no server or person sees them, and they don't change the mail. Target messages by message_ids (each message, every folder copy), thread_ids (the whole conversation, including replies that arrive later), or query (every local match of a search_messages query, up to 5000; an empty query is refused). Names are case-insensitive; use / to nest (tag:work also finds work/acme). Removing a tag from a message also removes it from its conversation. Find tagged mail with search_messages query tag:name or -tag:name; results carry each message's tags. list_tags shows existing tags; reuse their names rather than inventing near-duplicates.",
            [
                "account_id": stringProp("Account UUID or email. Required with message_ids or thread_ids. With query, comma-separated values or omitted for every account."),
                "account_ids": arrayProp("Optional list of account UUIDs or emails for query. Combined with account_id."),
                "message_ids": arrayProp("Message ids from search_messages or get_thread."),
                "thread_ids": arrayProp("Conversation ids from list_threads (or any message id in the conversation)."),
                "query": stringProp("Tag every match of this search_messages query instead of listing ids, e.g. `from:billing@example.com has:attachment`."),
                "mailbox": stringProp("Folders the query searches: everywhere (default), inbox, spam, trash, all, or a folder name."),
                "add": arrayProp("Tag names to add, e.g. [\"receipts\", \"travel/2026\"]. New names create the tag."),
                "remove": arrayProp("Tag names to remove."),
                "color": stringProp("Optional color for the tags in add: red, orange, yellow, green, mint, teal, blue, indigo, purple, pink, brown, gray, or none.")
            ]
        ),
        tool(
            "list_tags",
            "List local MailMCP tags with how many stored messages and conversations carry each. Search with tag:name in search_messages.",
            [
                "account_id": stringProp("Optional account UUID or email to count for; omit to count across every account.")
            ]
        ),
        tool(
            "confirm_send",
            "Confirm a pending send after the user asked you to send it. Still requires send safety mode.",
            [
                "pending_id": stringProp("Pending send UUID from send_message or list_pending_sends.")
            ],
            required: ["pending_id"]
        ),
        tool(
            "get_thread",
            "Read a conversation from the local copy, oldest first. Returns the newest limit messages (default 20, max 100); when hasOlder is true, nextCursor returns the ones before them. Pass a thread id from list_threads or any message id in the conversation. A message stored as headers only is downloaded once to read its text, as get_message does. " + linkHint,
            [
                "account_id": stringProp("Account UUID or email."),
                "thread_id": stringProp("Thread id or message id."),
                "limit": numberProp("Messages per page (default 20, max 100)."),
                "cursor": stringProp("nextCursor from the previous page, for older messages.")
            ],
            required: ["thread_id"]
        ),
        tool(
            "inbox_digest",
            "Unread snapshot of the local Inbox: aging mail, top senders, and snoozed items, with freshness.syncedAt. Read only; never contacts a mail server. " + linkHint,
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("How many unread items to sample (default 20).")
            ]
        ),
        tool(
            "list_contacts",
            "People you write to most, from the local copy of Sent mail.",
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("Maximum contacts (default 20).")
            ]
        ),
        tool(
            "suggest_recipients",
            "Filter frequent contacts (from the local copy of Sent mail) by a name or address fragment.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Substring to match."),
                "limit": numberProp("Maximum suggestions (default 8).")
            ]
        ),
        tool(
            "list_drafts",
            "List drafts in the mailbox. Does not send.",
            [
                "account_id": stringProp("Account UUID or email."),
                "limit": numberProp("Maximum drafts (default 20).")
            ]
        ),
        tool(
            "update_draft",
            "Replace an existing draft. Does not send.",
            [
                "account_id": stringProp("Account UUID or email."),
                "draft_id": stringProp("Draft id from list_drafts."),
                "to": arrayProp("Recipient email addresses."),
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
            "Move a message to a folder and/or apply labels. Nobody else is notified.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or a provider message id."),
                "folder": stringProp("Destination folder name, e.g. Applied intuition."),
                "add_labels": arrayProp("Labels to add."),
                "remove_labels": arrayProp("Labels to remove.")
            ],
            required: ["message_id"]
        ),
        tool(
            "file_search",
            "Move or label every match for a search into a folder. Creates the folder if needed. Use mailbox=all for Gmail All Mail (COPY/label, does not leave All Mail). Gmail queries like has:nouserlabels work. Empty query is refused.",
            [
                "account_id": stringProp("Account UUID or email."),
                "query": stringProp("Required search. IMAP: from:, to:, subject:, in:all. Gmail: has:nouserlabels and other web operators."),
                "folder": stringProp("Destination folder, e.g. Receipts/Orders."),
                "mailbox": stringProp("Optional source folder. spam, trash, everywhere, all, or a folder name. Default Inbox."),
                "limit": numberProp("Optional max messages to file this call. Use 200 for unlabeled Inbox pulls.")
            ],
            required: ["query", "folder"]
        ),
        tool(
            "snooze_message",
            "Hide a message from inbox_digest until a time. Local to this Mac; does not email anyone.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Location-aware id from search_messages, or a provider message id."),
                "until": stringProp("ISO-8601 date or +3d / +12h / +1w. Default +1d.")
            ],
            required: ["message_id"]
        ),
        tool(
            "reply_message",
            "Reply to a message. The original sender will receive mail. Requires send safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Message to reply to."),
                "body": stringProp("Your reply text."),
                "reply_all": stringProp("true to include original To/Cc.")
            ],
            required: ["message_id", "body"]
        ),
        tool(
            "import_imap_file",
            "One-time IMAP import from a local text file. Reads email/password pairs from disk; does not send the file anywhere. Skips addresses already in the vault.",
            [
                "path": stringProp("Absolute path to a local text file of email + app password pairs.")
            ],
            required: ["path"]
        ),
        tool(
            "forward_message",
            "Forward a message to someone else. Requires send safety mode.",
            [
                "account_id": stringProp("Account UUID or email."),
                "message_id": stringProp("Message to forward."),
                "to": arrayProp("New recipients."),
                "body": stringProp("Optional note above the forwarded mail.")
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
                    [
                        "id": $0.id.uuidString,
                        "email": $0.email,
                        "provider": $0.provider.rawValue,
                        "display_name": $0.displayName,
                        "last_error": $0.lastError ?? "",
                        "vault_id": state.vaultID(for: $0)?.uuidString ?? "",
                        "vault_name": state.vaultName(for: $0)
                    ]
                }
            }
            return try encode(rows)

        case "list_folders":
            let accountRef = string(arguments["account_id"])
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let census = try await runMCPRead(gate: mcpFastReadGate) {
                let folders = MailboxCacheStore.shared.cachedFolders(accountID: account.id)
                    .map { MailFolderCount(name: $0.name, messages: $0.messages, unseen: $0.unseen, selectable: $0.selectable, remoteID: $0.remoteID) }
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return FolderCensus(
                    account: account.email,
                    folderCount: folders.count,
                    note: folders.isEmpty
                        ? "No folders are stored for this account yet. Call sync_accounts, then list again."
                        : "From the local copy; counts are as of each folder's last sync and can overlap (Gmail All Mail includes Inbox, Sent, etc.).",
                    folders: folders,
                    freshness: freshness
                )
            }
            return try encode(census)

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
            let listing = try await runMCPRead(gate: mcpFastReadGate) {
                TagListing(
                    account: account?.email,
                    tags: MailboxCacheStore.shared.tagList(accountID: account?.id),
                    note: "Counts are of stored messages and of whole conversations. Find tagged mail with search_messages query tag:name; nested tags (name/child) are included."
                )
            }
            return try encode(listing)

        case "get_message":
            guard let id = string(arguments["message_id"]) else {
                throw MailMCPError.invalidInput("message_id is required")
            }
            let accountRef = string(arguments["account_id"])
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
                return try encodeLinked(cached)
            }
            var message = try await MailboxCacheStore.$currentReadLane.withValue(.background) {
                try await mail.getMessage(id: id)
            }
            let messageID = message.id
            message.tags = try await runMCPRead(gate: mcpFastReadGate) {
                MailboxCacheStore.shared.tagsByMessage(accountID: account.id, ids: [messageID])[messageID]
            }
            return try encodeLinked(message)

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
            return try encode(result)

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
            return try encodeLinked(digest)

        case "list_contacts":
            let accountRef = string(arguments["account_id"])
            let limit = LocalMailSearch.clampLimit(int(arguments["limit"]))
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let contactList = try await runMCPRead(gate: mcpFastReadGate) {
                let contacts = MailboxCacheStore.shared.frequentContacts(
                    accountID: account.id,
                    accountEmail: account.email,
                    limit: limit
                )
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return ContactList(account: account.email, contacts: contacts, freshness: freshness)
            }
            return try encode(contactList)

        case "suggest_recipients":
            let accountRef = string(arguments["account_id"])
            let query = (string(arguments["query"]) ?? "").lowercased()
            let limit = int(arguments["limit"]) ?? 8
            let (account, snapshot) = try await MainActor.run {
                let state = AppState.shared
                let account = try state.resolveAccount(idOrEmail: accountRef)
                return (account, MailboxFreshness.memorySnapshot(account, state: state))
            }
            let contactList = try await runMCPRead(gate: mcpFastReadGate) {
                let contacts = MailboxCacheStore.shared.frequentContacts(accountID: account.id, accountEmail: account.email, limit: 40)
                let filtered = query.isEmpty ? contacts : contacts.filter {
                    $0.address.lowercased().contains(query) || $0.name.lowercased().contains(query)
                }
                let freshness = snapshot.withSyncedAt(accountID: account.id)
                return ContactList(
                    account: account.email,
                    contacts: Array(filtered.prefix(limit)),
                    freshness: freshness
                )
            }
            return try encode(contactList)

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

    private struct FolderCensus: Encodable, Sendable {
        var account: String
        var folderCount: Int
        var note: String
        var folders: [MailFolderCount]
        var freshness: MailboxFreshness
    }

    private struct ContactList: Encodable, Sendable {
        var account: String
        var contacts: [MailContact]
        var freshness: MailboxFreshness
    }

    private struct TagListing: Encodable, Sendable {
        var account: String?
        var tags: [TagSummary]
        var note: String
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
        let request = LocalSearchRequest(
            query: string(arguments["query"]) ?? "",
            mailbox: string(arguments["mailbox"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            after: MailSearchQuery.parseDate(string(arguments["after"]) ?? ""),
            before: MailSearchQuery.parseDate(string(arguments["before"]) ?? ""),
            limit: int(arguments["limit"]),
            cursor: try LocalCursor.messagePosition(string(arguments["cursor"]))
        )
        let scopedSnapshots = try await MainActor.run {
            let state = AppState.shared
            let accounts = try state.resolveAccounts(ids: ids)
            return accounts.map { (account: $0, freshness: MailboxFreshness.memorySnapshot($0, state: state)) }
        }
        let result = try await runMCPRead(gate: mcpSearchGate) {
            let scoped = scopedSnapshots.map {
                (account: $0.account, freshness: $0.freshness.withSyncedAt(accountID: $0.account.id))
            }
            return try LocalMailSearch.search(accounts: scoped, request: request)
        }
        return try encodeLinked(result)
    }

    private static func getThread(arguments: [String: Any]) async throws -> String {
        guard let threadID = string(arguments["thread_id"])?.trimmingCharacters(in: .whitespacesAndNewlines), !threadID.isEmpty else {
            throw MailMCPError.invalidInput("thread_id is required")
        }
        let accountRef = string(arguments["account_id"])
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
        return try encodeLinked(LocalThreadResponse(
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
        ))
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
                    freshness: snapshot.withSyncedAt(accountID: account.id)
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
        var freshness: MailboxFreshness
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
                                return AccountProbe(
                                    account: account.email,
                                    accountID: account.id.uuidString,
                                    provider: account.provider.rawValue,
                                    status: "ok",
                                    ping: ping,
                                    folders: resolved.filter { !$0.name.isEmpty },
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
                            folders: [],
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
                accounts: rows,
                note: "Folder discovery only. Message counts were not fetched."
            )
        )
    }

    private struct AccountProbe: Encodable, Sendable {
        var account: String
        var accountID: String
        var provider: String
        var status: String
        var ping: String?
        var folders: [ResolvedMailbox]
        var error: String?
        var elapsedMs: Int
    }

    private struct AccountProbeResult: Encodable {
        var status: String
        var accounts: [AccountProbe]
        var note: String
    }

    private static func makeEncoder(pretty: Bool) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return encoder
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let data = try makeEncoder(pretty: true).encode(value)
        return String(decoding: data, as: UTF8.self)
    }

    private static func encode(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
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
