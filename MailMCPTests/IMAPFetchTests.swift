import XCTest
@testable import MailMCP

final class IMAPFetchTests: XCTestCase {
    func testParseFetchReadsPeekHeaderAndText() {
        let header = "From: Ada <ada@example.com>\r\nTo: you@example.com\r\nSubject: test\r\nContent-Type: multipart/alternative; boundary=\"000000000000a1b2c3d4e5f6a7b8\"\r\n\r\n"
        let text = """
        --000000000000a1b2c3d4e5f6a7b8\r
        Content-Type: text/plain; charset="UTF-8"\r
        \r
        test\r
        --000000000000a1b2c3d4e5f6a7b8--\r
        """
        let lines = [
            "* 1 FETCH (UID 3371 FLAGS (\\Seen) RFC822.SIZE 1234 BODY.PEEK[HEADER] {890}",
            "LITERAL \(Data(header.utf8).base64EncodedString())",
            " BODY.PEEK[TEXT]<0.200000> {200}",
            "LITERAL \(Data(text.utf8).base64EncodedString())",
            ")"
        ]
        let parsed = IMAPClient.parseFetch(lines: lines)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].uid, "3371")
        XCTAssertEqual(parsed[0].headers["from"], "Ada <ada@example.com>")
        XCTAssertEqual(parsed[0].headers["subject"], "test")
        let body = MIMEParser.plainText(from: parsed[0].headers, body: parsed[0].text)
        XCTAssertEqual(body.text, "test")
    }

    func testParseFetchHeaderOnContinuationLine() {
        let header = "From: Bob <bob@example.com>\r\nSubject: hello\r\n\r\n"
        let text = "hello body"
        let lines = [
            "* 1 FETCH (UID 42 FLAGS () RFC822.SIZE 10",
            " BODY[HEADER] {20}",
            "LITERAL \(Data(header.utf8).base64EncodedString())",
            " BODY[TEXT] {10}",
            "LITERAL \(Data(text.utf8).base64EncodedString())",
            ")"
        ]
        let parsed = IMAPClient.parseFetch(lines: lines)
        XCTAssertEqual(parsed.first?.headers["from"], "Bob <bob@example.com>")
        XCTAssertEqual(parsed.first?.text, "hello body")
    }

    func testMIMEDecodesQuotedPrintableHTML() {
        let raw = """
        From: Rewards <news@rewards.example.com>\r
        Subject: Reminder\r
        MIME-Version: 1.0\r
        Content-Type: multipart/alternative; boundary="b1"\r
        \r
        --b1\r
        Content-Type: text/plain; charset=UTF-8\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        Don=E2=80=99t miss out, offer ends Apr. 30. This line is long enough to be=\r
         soft wrapped.\r
        --b1\r
        Content-Type: text/html; charset=UTF-8\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        <table border=3D"0" cellpadding=3D"0"><tr><td>Don=E2=80=99t miss out</td></tr></table>\r
        --b1--\r
        """
        let parsed = MIMEParser.parse(raw: Data(raw.utf8))
        XCTAssertEqual(parsed.html?.trimmingCharacters(in: .whitespacesAndNewlines), "<table border=\"0\" cellpadding=\"0\"><tr><td>Don\u{2019}t miss out</td></tr></table>")
        XCTAssertEqual(parsed.text, "Don\u{2019}t miss out, offer ends Apr. 30. This line is long enough to be soft wrapped.")
        XCTAssertTrue(parsed.attachments.isEmpty)
    }

    func testMIMEWalksNestedMultipartWithBase64CharsetAndAttachment() {
        let html = Data("<p>Caf\u{E9} cr\u{E8}me</p>".data(using: .isoLatin1)!).base64EncodedString()
        let raw = """
        Content-Type: multipart/mixed; boundary=outer\r
        \r
        --outer\r
        Content-Type: multipart/alternative; boundary=inner\r
        \r
        --inner\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        plain body\r
        --inner\r
        Content-Type: text/html; charset=ISO-8859-1\r
        Content-Transfer-Encoding: base64\r
        \r
        \(html)\r
        --inner--\r
        --outer\r
        Content-Type: application/pdf; name="=?UTF-8?B?UmXMgXN1bcOpLnBkZg==?="\r
        Content-Disposition: attachment; filename="=?UTF-8?Q?R=C3=A9sum=C3=A9.pdf?="\r
        Content-Transfer-Encoding: base64\r
        \r
        JVBERi0xLjQK\r
        --outer--\r
        """
        let parsed = MIMEParser.parse(raw: Data(raw.utf8))
        XCTAssertEqual(parsed.text, "plain body")
        XCTAssertEqual(parsed.html?.trimmingCharacters(in: .whitespacesAndNewlines), "<p>Caf\u{E9} cr\u{E8}me</p>")
        XCTAssertEqual(parsed.attachments.count, 1)
        XCTAssertEqual(parsed.attachments.first?.id, "imap:2")
        XCTAssertEqual(parsed.attachments.first?.filename, "R\u{E9}sum\u{E9}.pdf")
        XCTAssertEqual(parsed.attachments.first?.mimeType, "application/pdf")
    }

    func testPartDataSlicesPartsAcrossLineEndingsAndUnclosedMultipart() {
        let payload = Data((0..<3000).map { UInt8($0 % 251) })
        let wrapped = payload.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        // Bare CR line endings, an indented delimiter, a preamble and no closing delimiter.
        let raw = "Content-Type: multipart/mixed; boundary=b\r\rpreamble\n--b\nContent-Type: text/plain\n\nfirst\n\n  --b  \r\n"
            + "Content-Type: application/octet-stream; name=blob.bin\r\nContent-Transfer-Encoding: base64\r\n\r\n\(wrapped)\r\n"
        let part = MIMEParser.partData(raw: Data(raw.utf8), section: "2")
        XCTAssertEqual(part?.data, payload)
        XCTAssertEqual(part?.meta.filename, "blob.bin")
        XCTAssertEqual(MIMEParser.parse(raw: Data(raw.utf8)).text, "first")
    }

    func testOmittingOneAttachmentKeepsTheOthers() throws {
        let first = Data((0..<5000).map { UInt8($0 % 241) })
        let second = Data("second file".utf8)
        let raw = """
        Subject: Two files\r
        Content-Type: multipart/mixed; boundary=m\r
        \r
        preamble\r
        --m\r
        Content-Type: text/plain\r
        \r
        Body text\r
        --m\r
        Content-Type: application/zip; name=a.zip\r
        Content-Disposition: attachment; filename=a.zip\r
        Content-Transfer-Encoding: base64\r
        \r
        \(first.base64EncodedString(options: .lineLength76Characters))\r
        --m\r
        Content-Type: text/plain; name=b.txt\r
        Content-Disposition: attachment; filename=b.txt\r
        \r
        second file\r
        --m--\r
        """
        let slim = try XCTUnwrap(MIMEParser.omitting(raw: Data(raw.utf8), sections: ["2"]))
        XCTAssertLessThan(slim.count, raw.utf8.count - 5000)
        XCTAssertNil(MIMEParser.partData(raw: slim, section: "2"), "A placeholder isn't the attachment")
        XCTAssertEqual(MIMEParser.partData(raw: slim, section: "3")?.data, second)
        XCTAssertEqual(MIMEParser.omittedAttachmentIDs(raw: slim), ["imap:2"])
        let parsed = MIMEParser.parse(raw: slim)
        XCTAssertEqual(parsed.text, "Body text")
        XCTAssertEqual(parsed.attachments.map(\.filename), ["a.zip", "b.txt"])
        XCTAssertEqual(parsed.attachments.first?.size, first.count)
        XCTAssertNil(MIMEParser.omitting(raw: slim, sections: ["2"]), "Already a placeholder")
        XCTAssertEqual(EML.storedLevel(slim), .full)
    }

    func testMIMEFallbackWithoutContentTypeHeader() {
        let raw = "--bound\r\nContent-Type: text/plain\r\n\r\nrecovered\r\n--bound--\r\n"
        let parsed = MIMEParser.plainText(from: [:], body: raw)
        XCTAssertEqual(parsed.text, "recovered")
    }

    func testDecodePartStripsCRLFQuotedPrintableSoftBreaks() {
        let raw = "Not rendering corre=\r\nctly? <a href=3D\"https://example.com/a=\r\nb\">Here=20= \r\nnow</a>"
        let decoded = MIMEParser.decodePart(Data(raw.utf8), encoding: "quoted-printable", charset: "utf-8")
        XCTAssertEqual(decoded, "Not rendering correctly? <a href=\"https://example.com/ab\">Here now</a>")
    }

    func testLegacyStoredTextEMLRepairsSoftBreaksOnRead() {
        let legacyEML = """
        From: Sender <sender@example.com>\r
        Subject: Newsletter\r
        MIME-Version: 1.0\r
        X-MailMCP-Stored: text\r
        Content-Type: multipart/mixed; boundary="b"\r
        \r
        --b\r
        Content-Type: text/html; charset=utf-8\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        <p>Not rendering corre=3D\r
        ctly? He=3D\r
        re is more.</p>\r
        --b--\r
        """
        let parsed = MIMEParser.parse(raw: Data(legacyEML.utf8))
        XCTAssertEqual(parsed.html?.trimmingCharacters(in: .whitespacesAndNewlines), "<p>Not rendering correctly? Here is more.</p>")

        // Newly saved v2 textOnly EMLs also report storedLevel == .text.
        let v2 = EML.textOnly(
            headerBlock: Data("From: a@example.com\r\nSubject: Hi\r\n\r\n".utf8),
            text: "Hello",
            html: "<p>Hello</p>",
            omitted: []
        )
        XCTAssertEqual(EML.storedLevel(v2), .text)
    }
}
