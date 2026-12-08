import Foundation

final class GraphProvider: MailProviding, AttachmentProgressProviding, @unchecked Sendable {
    private let account: MailAccount
    private var tokens: OAuthTokens
    private let onTokens: @MainActor (OAuthTokens) -> Void

    init(account: MailAccount, tokens: OAuthTokens, onTokens: @escaping @MainActor (OAuthTokens) -> Void) {
        self.account = account
        self.tokens = tokens
        self.onTokens = onTokens
    }

    func testConnection() async throws -> String {
        let me = try await getJSON(path: "me")
        let email = (me["mail"] as? String) ?? (me["userPrincipalName"] as? String) ?? account.email
        return "Microsoft Graph OK — \(email)"
    }

    func fetchWatermark() async throws -> String {
        let json = try await getJSON(path: "me/mailFolders/inbox?$select=totalItemCount,unreadItemCount")
        let total = json["totalItemCount"] as? Int ?? 0
        let unread = json["unreadItemCount"] as? Int ?? 0
        return "graph:m=\(total):u=\(unread)"
    }

    func listFolders(includeCounts: Bool) async throws -> [MailFolderCount] {
        let json = try await getJSON(path: "me/mailFolders?$top=100")
        let folders = json["value"] as? [[String: Any]] ?? []
        return folders.compactMap { folder in
            guard let name = folder["displayName"] as? String else { return nil }
            return MailFolderCount(
                name: name,
                messages: includeCounts ? folder["totalItemCount"] as? Int : nil,
                unseen: includeCounts ? folder["unreadItemCount"] as? Int : nil,
                selectable: true,
                remoteID: folder["id"] as? String
            )
        }
    }

    func resolveMailboxes(_ requested: [String]) async throws -> [ResolvedMailbox] {
        let folders = try await listFolders(includeCounts: false)
        var hints = folders.map { FolderHint(name: $0.name, remoteID: $0.remoteID) }
        let wellKnown: [(String, String, MailboxKind)] = [
            ("Inbox", "inbox", .inbox),
            ("Junk Email", "junkemail", .spam),
            ("Deleted Items", "deleteditems", .trash),
            ("Archive", "archive", .archive)
        ]
        for item in wellKnown where !hints.contains(where: { $0.kind == item.2 }) {
            hints.append(FolderHint(name: item.0, remoteID: item.1, kind: item.2))
        }
        let requests = requested.flatMap { MailboxRequest.parse($0) }
        var resolved = MailboxMatcher.resolve(requests, folders: hints)
        for index in resolved.indices where resolved[index].name.isEmpty {
            if resolved[index].kind == MailboxKind.spam.rawValue {
                resolved[index].name = "Junk Email"
                resolved[index].remoteID = "junkemail"
            } else if resolved[index].kind == MailboxKind.trash.rawValue {
                resolved[index].name = "Deleted Items"
                resolved[index].remoteID = "deleteditems"
            } else if resolved[index].kind == MailboxKind.inbox.rawValue {
                resolved[index].name = "Inbox"
                resolved[index].remoteID = "inbox"
            }
        }
        return resolved
    }

    func searchFoldered(_ request: FolderSearchSpec) async throws -> [MailSummary] {
        if IMAPSearchQuery.looksLikeGmailRaw(request.query) {
            throw MailMCPError.notImplemented("Outlook does not support Gmail search operators")
        }
        var hits: [MailSummary] = []
        let boxes = request.mailboxes.isEmpty ? ["inbox"] : request.mailboxes
        for mailbox in boxes {
            try Task.checkCancellation()
            let folderID = graphFolderID(mailbox)
            let kind = MailboxMatcher.kind(ofName: mailbox)
            let found = try await searchFolder(
                folderID: folderID,
                query: request.query,
                limit: request.limit,
                mailbox: mailbox,
                kind: kind.rawValue
            )
            let dated = found.filter { summary in
                if let after = request.after, let date = summary.date, date < after { return false }
                if let before = request.before, let date = summary.date, date >= before { return false }
                return true
            }
            hits.append(contentsOf: dated)
            if hits.count >= request.limit { break }
        }
        return Array(hits.prefix(max(request.limit, 1)))
    }

    func messageCount(query: String) async throws -> Int {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let json = try await getJSON(path: "me/mailFolders/inbox")
            return (json["totalItemCount"] as? Int) ?? 0
        }
        return try await search(query: query, limit: 50).count
    }

    func search(query: String, limit: Int) async throws -> [MailSummary] {
        let top = min(max(limit, 1), 50)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if trimmed.isEmpty {
            path = "me/messages?$top=\(top)&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories"
        } else if trimmed.lowercased() == "is:unread" || trimmed.lowercased() == "unseen" {
            path = "me/messages?$top=\(top)&$filter=isRead eq false&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories"
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            path = "me/messages?$top=\(top)&$search=%22\(encoded)%22&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories"
        }
        let json = try await getJSON(path: path)
        let items = json["value"] as? [[String: Any]] ?? []
        return items.compactMap { summary(from: $0) }
    }

    func getMessage(id: String) async throws -> MailMessage {
        let json = try await getJSON(path: "me/messages/\(id)")
        return message(from: json)
    }

    func listThreads(query: String?, limit: Int) async throws -> [MailThread] {
        let messages = try await search(query: query ?? "", limit: limit)
        var groups: [String: [MailSummary]] = [:]
        for message in messages {
            groups[message.threadID ?? message.id, default: []].append(message)
        }
        return groups.map { key, items in
            let newest = items.max { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) } ?? items[0]
            return MailThread(
                id: key,
                accountID: account.id,
                accountEmail: account.email,
                subject: newest.subject,
                participants: Array(Set(items.map(\.from))),
                snippet: newest.snippet,
                date: newest.date,
                messageCount: items.count,
                isUnread: items.contains(where: \.isUnread)
            )
        }
        .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
    }

    func modify(id: String, action: MailModifyAction, label: String?) async throws {
        switch action {
        case .markRead, .markUnread:
            let body = try JSONSerialization.data(withJSONObject: ["isRead": action == .markRead])
            _ = try await authorized(path: "me/messages/\(id)", method: "PATCH", body: body)
        case .star, .unstar:
            let body = try JSONSerialization.data(withJSONObject: ["flag": ["flagStatus": action == .star ? "flagged" : "notFlagged"]])
            _ = try await authorized(path: "me/messages/\(id)", method: "PATCH", body: body)
        case .trash:
            _ = try await authorized(path: "me/messages/\(id)/move", method: "POST", body: try JSONSerialization.data(withJSONObject: ["destinationId": "deleteditems"]))
        case .archive:
            _ = try await authorized(path: "me/messages/\(id)/move", method: "POST", body: try JSONSerialization.data(withJSONObject: ["destinationId": "archive"]))
        case .addLabel:
            if let label {
                let current = try await getJSON(path: "me/messages/\(id)?$select=categories")
                var categories = current["categories"] as? [String] ?? []
                if !categories.contains(label) { categories.append(label) }
                let body = try JSONSerialization.data(withJSONObject: ["categories": categories])
                _ = try await authorized(path: "me/messages/\(id)", method: "PATCH", body: body)
            }
        case .removeLabel:
            if let label {
                let current = try await getJSON(path: "me/messages/\(id)?$select=categories")
                let categories = (current["categories"] as? [String] ?? []).filter { $0 != label }
                let body = try JSONSerialization.data(withJSONObject: ["categories": categories])
                _ = try await authorized(path: "me/messages/\(id)", method: "PATCH", body: body)
            }
        }
    }

    func createDraft(to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String {
        let payload = graphMessage(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
        let json = try await authorizedJSON(path: "me/messages", method: "POST", body: try JSONSerialization.data(withJSONObject: payload))
        return (json["id"] as? String) ?? "draft"
    }

    func send(to: [String], cc: [String], bcc: [String], subject: String, body: String, extraHeaders: [String: String] = [:]) async throws -> String {
        var message = graphMessage(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
        if !extraHeaders.isEmpty {
            message["internetMessageHeaders"] = extraHeaders.map { ["name": $0.key, "value": $0.value] }
        }
        _ = try await authorized(path: "me/sendMail", method: "POST", body: try JSONSerialization.data(withJSONObject: ["message": message]))
        return "sent"
    }

    func getThread(id: String, limit: Int) async throws -> [MailMessage] {
        let json = try await getJSON(path: "me/messages?$filter=conversationId eq '\(id)'&$top=\(min(max(limit, 1), 50))")
        let items = json["value"] as? [[String: Any]] ?? []
        return items.map { message(from: $0) }
    }

    func listDrafts(limit: Int) async throws -> [MailDraft] {
        let json = try await getJSON(path: "me/mailFolders/drafts/messages?$top=\(min(max(limit, 1), 50))&$select=id,subject,toRecipients,ccRecipients,bodyPreview,receivedDateTime")
        let items = json["value"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return MailDraft(
                id: id,
                accountEmail: account.email,
                to: addresses(item["toRecipients"]),
                cc: addresses(item["ccRecipients"]),
                subject: item["subject"] as? String ?? "(no subject)",
                snippet: item["bodyPreview"] as? String ?? "",
                date: ISO8601DateFormatter().date(from: item["receivedDateTime"] as? String ?? "")
            )
        }
    }

    func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, body: String) async throws -> String {
        let payload = graphMessage(to: to, cc: cc, bcc: bcc, subject: subject, body: body)
        _ = try await authorized(path: "me/messages/\(id)", method: "PATCH", body: try JSONSerialization.data(withJSONObject: payload))
        return id
    }

    func deleteDraft(id: String) async throws {
        _ = try await authorized(path: "me/messages/\(id)", method: "DELETE", body: nil)
    }

    func fileMessage(id: String, folder: String?, addLabels: [String], removeLabels: [String]) async throws {
        if let folder, !folder.isEmpty {
            let folders = try await listFolders()
            let match = folders.first { $0.name.caseInsensitiveCompare(folder) == .orderedSame }
            let dest = match?.remoteID ?? match?.name ?? folder
            _ = try await authorized(
                path: "me/messages/\(id)/move",
                method: "POST",
                body: try JSONSerialization.data(withJSONObject: ["destinationId": dest])
            )
        }
        for label in addLabels {
            try await modify(id: id, action: .addLabel, label: label)
        }
        for label in removeLabels {
            try await modify(id: id, action: .removeLabel, label: label)
        }
    }

    func frequentContacts(limit: Int) async throws -> [MailContact] {
        let json = try await getJSON(path: "me/mailFolders/sentitems/messages?$top=40&$select=toRecipients")
        let items = json["value"] as? [[String: Any]] ?? []
        var counts: [String: Int] = [:]
        for item in items {
            for raw in addresses(item["toRecipients"]) {
                counts[raw.lowercased(), default: 0] += 1
            }
        }
        return counts.map { MailContact(address: $0.key, name: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
            .prefix(limit)
            .map { $0 }
    }

    func getAttachment(messageID: String, attachmentID: String) async throws -> MailAttachmentData {
        try await getAttachment(messageID: messageID, attachmentID: attachmentID, expectedSize: nil, onProgress: { _ in })
    }

    func getAttachment(
        messageID: String,
        attachmentID: String,
        expectedSize: Int?,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> MailAttachmentData {
        let estimatedHTTPBytes = expectedSize.map { Int64(Double($0) * 1.35) + 512 }
        let data = try await authorizedWithProgress(
            path: "me/messages/\(messageID)/attachments/\(attachmentID)",
            expectedBytes: estimatedHTTPBytes,
            onProgress: onProgress
        )
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailMCPError.provider("Graph returned non-JSON")
        }
        return MailAttachmentData(
            meta: MailAttachmentMeta(
                id: attachmentID,
                filename: json["name"] as? String ?? "attachment",
                mimeType: json["contentType"] as? String ?? "application/octet-stream",
                size: json["size"] as? Int
            ),
            dataBase64: json["contentBytes"] as? String ?? ""
        )
    }

    private func summary(from json: [String: Any]) -> MailSummary? {
        guard let id = json["id"] as? String else { return nil }
        return MailSummary(
            id: id,
            accountID: account.id,
            accountEmail: account.email,
            threadID: json["conversationId"] as? String,
            from: address(json["from"]),
            to: addresses(json["toRecipients"]),
            subject: json["subject"] as? String ?? "(no subject)",
            date: ISO8601DateFormatter().date(from: json["receivedDateTime"] as? String ?? ""),
            snippet: json["bodyPreview"] as? String ?? "",
            isUnread: (json["isRead"] as? Bool) == false,
            labels: graphLabels(from: json),
            mailbox: nil,
            mailboxKind: nil
        )
    }

    private func graphLabels(from json: [String: Any]) -> [String] {
        var labels = json["categories"] as? [String] ?? []
        if let flag = json["flag"] as? [String: Any],
           let status = flag["flagStatus"] as? String,
           status.caseInsensitiveCompare("flagged") == .orderedSame,
           !labels.contains(where: { $0.caseInsensitiveCompare("STARRED") == .orderedSame }) {
            labels.append("STARRED")
        }
        return labels
    }

    private func message(from json: [String: Any]) -> MailMessage {
        let body = json["body"] as? [String: Any] ?? [:]
        let content = body["content"] as? String ?? ""
        let type = (body["contentType"] as? String ?? "").lowercased()
        let attachmentsJSON = json["attachments"] as? [[String: Any]] ?? []
        let attachments = attachmentsJSON.compactMap { item -> MailAttachmentMeta? in
            guard let id = item["id"] as? String else { return nil }
            return MailAttachmentMeta(
                id: id,
                filename: item["name"] as? String ?? "attachment",
                mimeType: item["contentType"] as? String ?? "application/octet-stream",
                size: item["size"] as? Int
            )
        }
        return MailMessage(
            id: json["id"] as? String ?? "",
            accountID: account.id,
            accountEmail: account.email,
            threadID: json["conversationId"] as? String,
            from: address(json["from"]),
            to: addresses(json["toRecipients"]),
            cc: addresses(json["ccRecipients"]),
            bcc: addresses(json["bccRecipients"]),
            subject: json["subject"] as? String ?? "(no subject)",
            date: ISO8601DateFormatter().date(from: json["receivedDateTime"] as? String ?? ""),
            body: type == "html" ? MailText.plainText(fromHTML: content) : content,
            bodyHTML: type == "html" ? content : nil,
            isUnread: (json["isRead"] as? Bool) == false,
            labels: graphLabels(from: json),
            attachments: attachments,
            mailbox: nil,
            mailboxKind: nil
        )
    }

    private func graphMessage(to: [String], cc: [String], bcc: [String], subject: String, body: String) -> [String: Any] {
        [
            "subject": subject,
            "body": ["contentType": "Text", "content": body],
            "toRecipients": to.map { ["emailAddress": ["address": $0]] },
            "ccRecipients": cc.map { ["emailAddress": ["address": $0]] },
            "bccRecipients": bcc.map { ["emailAddress": ["address": $0]] }
        ]
    }

    private func address(_ value: Any?) -> String {
        guard let object = value as? [String: Any],
              let email = object["emailAddress"] as? [String: Any] else { return "" }
        let address = email["address"] as? String ?? ""
        if let name = email["name"] as? String, !name.isEmpty {
            return "\(name) <\(address)>"
        }
        return address
    }

    private func searchFolder(
        folderID: String,
        query: String,
        limit: Int,
        mailbox: String,
        kind: String
    ) async throws -> [MailSummary] {
        let top = min(max(limit, 1), 50)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if trimmed.isEmpty {
            path = "me/mailFolders/\(folderID)/messages?$top=\(top)&$orderby=receivedDateTime desc&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories,parentFolderId"
        } else if trimmed.lowercased() == "is:unread" || trimmed.lowercased() == "unseen" {
            path = "me/mailFolders/\(folderID)/messages?$top=\(top)&$filter=isRead eq false&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories,parentFolderId"
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            path = "me/mailFolders/\(folderID)/messages?$top=\(top)&$search=%22\(encoded)%22&$select=id,subject,from,toRecipients,receivedDateTime,bodyPreview,isRead,conversationId,categories,parentFolderId"
        }
        let json = try await getJSON(path: path)
        let items = json["value"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard var row = summary(from: item) else { return nil }
            row.mailbox = mailbox
            row.mailboxKind = kind
            return row
        }
    }

    private func graphFolderID(_ mailbox: String) -> String {
        switch MailboxMatcher.kind(ofName: mailbox) {
        case .spam: return "junkemail"
        case .trash: return "deleteditems"
        case .inbox: return "inbox"
        case .archive: return "archive"
        case .sent: return "sentitems"
        case .drafts: return "drafts"
        default:
            let lower = mailbox.lowercased()
            if ["junkemail", "deleteditems", "inbox", "archive", "sentitems", "drafts"].contains(lower) {
                return lower
            }
            return mailbox.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? mailbox
        }
    }

    private func addresses(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).map { address($0) }.filter { !$0.isEmpty }
    }

    private func getJSON(path: String) async throws -> [String: Any] {
        try await authorizedJSON(path: path, method: "GET", body: nil)
    }

    private func authorizedJSON(path: String, method: String, body: Data?) async throws -> [String: Any] {
        let data = try await authorized(path: path, method: method, body: body)
        if data.isEmpty { return [:] }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MailMCPError.provider("Graph returned non-JSON")
        }
        return json
    }

    private func authorized(path: String, method: String, body: Data?) async throws -> Data {
        try await refreshIfNeeded()
        guard let url = URL(string: "https://graph.microsoft.com/v1.0/\(path)") else {
            throw MailMCPError.provider("Bad Graph URL")
        }
        var headers: [String: String] = [:]
        if path.contains("$search=") {
            headers["ConsistencyLevel"] = "eventual"
        }
        let (data, response) = try await HTTPJSON.request(url: url, method: method, token: tokens.accessToken, body: body, headers: headers)
        if response.statusCode == 401 {
            tokens = try await OAuthClient.refresh(tokens: tokens)
            await MainActor.run { onTokens(tokens) }
            let retry = try await HTTPJSON.request(url: url, method: method, token: tokens.accessToken, body: body, headers: headers)
            if !(200..<300).contains(retry.1.statusCode) {
                throw MailMCPError.provider(String(data: retry.0, encoding: .utf8) ?? "Graph HTTP \(retry.1.statusCode)")
            }
            return retry.0
        }
        if !(200..<300).contains(response.statusCode) {
            throw MailMCPError.provider(String(data: data, encoding: .utf8) ?? "Graph HTTP \(response.statusCode)")
        }
        return data
    }

    private func authorizedWithProgress(
        path: String,
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Data {
        try await refreshIfNeeded()
        guard let url = URL(string: "https://graph.microsoft.com/v1.0/\(path)") else {
            throw MailMCPError.provider("Bad Graph URL")
        }
        let (data, response) = try await HTTPJSON.requestWithProgress(
            url: url,
            method: "GET",
            token: tokens.accessToken,
            expectedBytes: expectedBytes,
            onProgress: onProgress
        )
        if response.statusCode == 401 {
            tokens = try await OAuthClient.refresh(tokens: tokens)
            await MainActor.run { onTokens(tokens) }
            let retry = try await HTTPJSON.requestWithProgress(
                url: url,
                method: "GET",
                token: tokens.accessToken,
                expectedBytes: expectedBytes,
                onProgress: onProgress
            )
            if !(200..<300).contains(retry.1.statusCode) {
                throw MailMCPError.provider(String(data: retry.0, encoding: .utf8) ?? "Graph HTTP \(retry.1.statusCode)")
            }
            return retry.0
        }
        if !(200..<300).contains(response.statusCode) {
            throw MailMCPError.provider(String(data: data, encoding: .utf8) ?? "Graph HTTP \(response.statusCode)")
        }
        return data
    }

    private func refreshIfNeeded() async throws {
        guard tokens.isAccessTokenExpired else { return }
        tokens = try await OAuthClient.refresh(tokens: tokens)
        await MainActor.run { onTokens(tokens) }
    }
}

extension GraphProvider: MailMirrorSource {
    private static let listFields = "id,internetMessageId,isRead,categories,flag,subject,from,toRecipients,ccRecipients,receivedDateTime,bodyPreview,conversationId"

    /// Lists every folder but Drafts, drops rows the server no longer has, adds new ones (headers rebuilt from
    /// the listing, keyed by Message-ID because Graph ids change when mail moves), refreshes read state, then
    /// stores content up to the account's level.
    func mirror(_ context: MirrorContext) async throws -> Bool {
        let store = context.store
        context.progress("Checking folders…")
        let folders = try await listFolders(includeCounts: false)
        store.saveFolders(folders, accountID: account.id)

        let local = store.accountRowIDs(accountID: account.id)
        var seen = Set<String>()
        var updates: [(id: String, isUnread: Bool, labels: [String], mailbox: String?)] = []
        for folder in folders where MailboxMatcher.kind(ofName: folder.name) != .drafts {
            guard let folderID = folder.remoteID else { continue }
            var next: String? = "me/mailFolders/\(folderID)/messages?$top=100&$select=\(Self.listFields)"
            var rows: [MirrorRow] = []
            var contents: [(key: String, header: Data, rawSize: Int?)] = []
            while let path = next {
                if context.shouldStop || Task.isCancelled { return false }
                context.progress("Listing \(folder.name) (\(seen.count.formatted()))…")
                let json = try await getJSON(path: path)
                let items = json["value"] as? [[String: Any]] ?? []
                context.countBytes(items.count * 700)
                for item in items {
                    guard let id = item["id"] as? String else { continue }
                    seen.insert(id)
                    let labels = graphLabels(from: item)
                    let unread = (item["isRead"] as? Bool) == false
                    if local[id] != nil {
                        updates.append((id, unread, labels, folder.name))
                        continue
                    }
                    let header = EML.synthesizedHeaderBlock(
                        from: address(item["from"]),
                        to: addresses(item["toRecipients"]),
                        cc: addresses(item["ccRecipients"]),
                        subject: item["subject"] as? String ?? "",
                        date: ISO8601DateFormatter().date(from: item["receivedDateTime"] as? String ?? ""),
                        messageID: item["internetMessageId"] as? String
                    )
                    let row = MailMirror.row(
                        account: account,
                        id: id,
                        mailbox: folder.name,
                        uid: nil,
                        header: header,
                        flags: labels,
                        isUnread: unread,
                        snippet: item["bodyPreview"] as? String ?? "",
                        threadID: item["conversationId"] as? String
                    )
                    rows.append(row)
                    contents.append((row.contentKey, header, nil))
                }
                MailMirror.saveHeaderContent(contents, context: context)
                store.saveMirrorRows(rows)
                rows = []
                contents = []
                next = (json["@odata.nextLink"] as? String).map {
                    $0.replacingOccurrences(of: "https://graph.microsoft.com/v1.0/", with: "")
                }
            }
        }
        store.updateRowState(accountID: account.id, updates)
        store.deleteRows(accountID: account.id, ids: local.keys.filter { !seen.contains($0) })

        if context.level > .headers {
            return try await MailMirror.upgradeByRaw(context, source: self)
        }
        return true
    }

    func fetchRaw(id: String) async throws -> Data {
        try await authorized(path: "me/messages/\(id)/$value", method: "GET", body: nil)
    }
}

enum GraphUserInfo {
    static func email(tokens: OAuthTokens) async throws -> String {
        guard let url = URL(string: "https://graph.microsoft.com/v1.0/me") else {
            throw MailMCPError.oauth("Bad Graph me URL")
        }
        let (data, response) = try await HTTPJSON.request(url: url, token: tokens.accessToken)
        if !(200..<300).contains(response.statusCode) {
            throw MailMCPError.oauth(String(data: data, encoding: .utf8) ?? "me failed")
        }
        let json = try OAuthClient.decodeJSON(data)
        if let mail = json["mail"] as? String, !mail.isEmpty { return mail }
        if let upn = json["userPrincipalName"] as? String { return upn }
        throw MailMCPError.oauth("Microsoft profile did not include email")
    }
}
