import XCTest
@testable import MailMCP

final class MessageLinkTests: XCTestCase {
    private let accountID = UUID(uuidString: "6F1C1A52-1D3B-4B7A-9E59-2E1B0C7D4F10")!

    func testRoundTripsIMAPLocator() {
        let id = MessageLocator.imap(folder: "[Gmail]/Spam", uid: "99").wire
        let url = MessageLink(accountID: accountID, messageID: id).url
        XCTAssertEqual(url.scheme, "mailmcp")
        XCTAssertEqual(url.host, "message")
        let parsed = MessageLink(url: url)
        XCTAssertEqual(parsed?.accountID, accountID)
        XCTAssertEqual(parsed?.messageID, id)
        XCTAssertEqual(parsed.map { MessageLocator.parse($0.messageID).imapFolder }, "[Gmail]/Spam")
    }

    func testRoundTripsGraphIdWithReservedCharacters() {
        let id = "AAMkAGI2+TU/x=&y=="
        let url = MessageLink(accountID: accountID, messageID: id).url
        XCTAssertFalse(url.absoluteString.contains("+"))
        XCTAssertFalse(url.absoluteString.contains("&y"))
        XCTAssertEqual(MessageLink(url: url)?.messageID, id)
    }

    func testToolResultsLinkMessagesButNotThreads() throws {
        struct Result: Encodable {
            var messages: [MailSummary]
            var threads: [MailThread]
        }
        let id = MessageLocator.imap(folder: "INBOX", uid: "42").wire
        let result = Result(
            messages: [MailSummary(id: id, accountID: accountID, accountEmail: "me@example.com", from: "a@example.com",
                                   to: [], subject: "Hi", date: nil, snippet: "", isUnread: false, labels: [])],
            threads: [MailThread(id: "t1", accountID: accountID, accountEmail: "me@example.com", subject: "Hi",
                                 participants: [], snippet: "", date: nil, messageCount: 1, isUnread: false)]
        )
        let json = try MailMCPTools.encodeLinked(result)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let message = try XCTUnwrap((object["messages"] as? [[String: Any]])?.first)
        let link = try XCTUnwrap(message["link"] as? String)
        XCTAssertEqual(MessageLink(url: try XCTUnwrap(URL(string: link)))?.messageID, id)
        XCTAssertNil((object["threads"] as? [[String: Any]])?.first?["link"])
        XCTAssertFalse(json.contains("\\/"), "links stay readable for agents")
    }

    func testRejectsIncompleteOrForeignLinks() {
        XCTAssertNil(MessageLink(url: URL(string: "mailmcp://message?id=abc")!))
        XCTAssertNil(MessageLink(url: URL(string: "mailmcp://message?account=not-a-uuid&id=abc")!))
        XCTAssertNil(MessageLink(url: URL(string: "mailmcp://message?account=\(accountID.uuidString)&id=")!))
        XCTAssertNil(MessageLink(url: URL(string: "mailmcp://oauth/callback?code=1")!))
        XCTAssertTrue(MessageLink.isMessageURL(URL(string: "mailmcp://message?id=abc")!))
        XCTAssertFalse(MessageLink.isMessageURL(URL(string: "mailmcp://oauth/callback")!))
    }

    func testStandaloneWindowLayoutIdentifiersTitlesAndCascade() {
        let link = MessageLink(accountID: accountID, messageID: "INBOX:42")
        let identifier = StandaloneMessageWindowLayout.windowIdentifier(for: link)
        XCTAssertTrue(StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(identifier))
        XCTAssertFalse(StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(NSUserInterfaceItemIdentifier("recent-calls")))
        XCTAssertFalse(StandaloneMessageWindowLayout.isStandaloneWindowIdentifier(nil))

        XCTAssertEqual(StandaloneMessageWindowLayout.defaultContentSize, NSSize(width: 780, height: 700))
        XCTAssertEqual(StandaloneMessageWindowLayout.windowTitle(for: "  Project Update  "), "Project Update")
        XCTAssertEqual(StandaloneMessageWindowLayout.windowTitle(for: "   "), "(no subject)")
        XCTAssertEqual(StandaloneMessageWindowLayout.windowTitle(for: nil), "(no subject)")

        XCTAssertEqual(
            StandaloneMessageWindowLayout.windowSubtitle(accountEmail: "alice@example.com", folder: "INBOX"),
            "alice@example.com · Inbox"
        )
        XCTAssertEqual(
            StandaloneMessageWindowLayout.windowSubtitle(accountEmail: "alice@example.com", folder: nil),
            "alice@example.com"
        )
        XCTAssertEqual(
            StandaloneMessageWindowLayout.windowSubtitle(accountEmail: nil, folder: "INBOX"),
            ""
        )

        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let first = StandaloneMessageWindowLayout.cascadedOrigin(
            windowSize: NSSize(width: 780, height: 700),
            visibleFrame: screen,
            cascadeIndex: 0
        )
        let second = StandaloneMessageWindowLayout.cascadedOrigin(
            windowSize: NSSize(width: 780, height: 700),
            visibleFrame: screen,
            cascadeIndex: 1
        )
        XCTAssertEqual(second.x - first.x, StandaloneMessageWindowLayout.cascadeStep)
        XCTAssertEqual(first.y - second.y, StandaloneMessageWindowLayout.cascadeStep)
    }

    func testMailBodyDocumentHideScrollbarsFlag() {
        let htmlMessage = MailMessage(
            id: "INBOX:1",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "bob@example.com",
            to: ["alice@example.com"],
            cc: [],
            bcc: [],
            subject: "Hello",
            date: nil,
            body: "Hello",
            bodyHTML: "<p>Hello</p>",
            isUnread: false,
            labels: [],
            attachments: []
        )
        let plainMessage = MailMessage(
            id: "INBOX:2",
            accountID: accountID,
            accountEmail: "alice@example.com",
            from: "bob@example.com",
            to: ["alice@example.com"],
            cc: [],
            bcc: [],
            subject: "Hello",
            date: nil,
            body: "Plain text body",
            bodyHTML: nil,
            isUnread: false,
            labels: [],
            attachments: []
        )

        let htmlHidden = MailBodyDocument.html(for: htmlMessage, allowRemoteContent: false, hideScrollbars: true)
        let htmlDefault = MailBodyDocument.html(for: htmlMessage, allowRemoteContent: false, hideScrollbars: false)
        XCTAssertTrue(htmlHidden.contains("::-webkit-scrollbar"))
        XCTAssertTrue(htmlHidden.contains("scrollbar-width: none"))
        XCTAssertFalse(htmlDefault.contains("::-webkit-scrollbar"))

        let plainHidden = MailBodyDocument.html(for: plainMessage, allowRemoteContent: false, hideScrollbars: true)
        let plainDefault = MailBodyDocument.html(for: plainMessage, allowRemoteContent: false, hideScrollbars: false)
        XCTAssertTrue(plainHidden.contains("::-webkit-scrollbar"))
        XCTAssertFalse(plainDefault.contains("::-webkit-scrollbar"))
    }

    @MainActor
    func testMessageURLRoutesToStandaloneOpenerOrQueuesWhileLocked() {
        let state = AppState()
        var opened: [MessageLink] = []
        state.standaloneMessageOpener = { opened.append($0) }

        let link = MessageLink(accountID: accountID, messageID: "INBOX:77")

        // Locked: queues link without opening or touching main-window messageOpenRequest.
        state.isUnlocked = false
        XCTAssertTrue(state.handleMessageURL(link.url))
        XCTAssertEqual(state.pendingMessageLink, link)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertNil(state.messageOpenRequest)

        // Unlock + consume: dispatches to standalone opener and clears pendingMessageLink.
        state.isUnlocked = true
        state.openPendingMessageLink()
        XCTAssertNil(state.pendingMessageLink)
        XCTAssertEqual(opened, [link])
        XCTAssertNil(state.messageOpenRequest)

        // Already unlocked: opens directly in standalone window without queueing.
        let second = MessageLink(accountID: accountID, messageID: "INBOX:78")
        XCTAssertTrue(state.handleMessageURL(second.url))
        XCTAssertNil(state.pendingMessageLink)
        XCTAssertEqual(opened, [link, second])
        XCTAssertNil(state.messageOpenRequest)

        // Requesting in-message find stores the scoping window number.
        state.requestInMessageFind(inWindowNumber: 42)
        XCTAssertEqual(state.inMessageFindWindowNumber, 42)
        XCTAssertEqual(state.inMessageFindRequest, 1)
    }
}
