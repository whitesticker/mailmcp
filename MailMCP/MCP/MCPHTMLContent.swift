import Foundation

/// Converts HTML email bodies into compact, agent-friendly Markdown-lite text:
/// - Preserves real table rows as `cell1 | cell2 | cell3`, keeping interior empty cells so columns stay aligned,
///   while stripping leading/trailing empty cells so single-cell layout tables never gain stray pipes.
/// - Preserves actionable hyperlinks inline as `[label](url)` (or as supplementary `links` when `text/plain`
///   omits HTML destinations), prioritizing high-value user actions over promotional links, never mutating URLs,
///   and reporting `linksOmitted` whenever a cap drops qualifying links.
/// - Detects HTML-only bodies (already flattened by `MailText.plainText`) and stub `text/plain` placeholders
///   so agents never lose transactional links or need a second `include_html: true` call.
enum MCPHTMLContent {
    struct ExtractedLink: Encodable, Equatable, Sendable {
        var text: String
        var url: String
    }

    struct BodyExtraction: Equatable, Sendable {
        var body: String
        /// Supplementary HTML links whose destinations are absent from `body`.
        var links: [ExtractedLink]
        /// Count of qualifying non-noise unique links omitted due to link budget cap (0 when none omitted).
        var linksOmitted: Int
    }

    private struct CandidateAnchor {
        var label: String
        var url: String
        var priority: Int // 0 = high-value action, 1 = regular, 2 = unsubscribe/preferences
    }

    private static let cellSeparator = "\u{001F}"
    private static let maxInlineLinks = 20
    private static let maxSupplementaryLinks = 12
    private static let longTrackerURLThreshold = 350

    /// Chooses the cleanest, most complete agent-readable body from `(body, html)` without emitting raw HTML.
    static func extract(body: String, html: String?) -> BodyExtraction {
        guard let html, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return BodyExtraction(body: normalizeWhitespace(body), links: [], linksOmitted: 0)
        }

        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldUseHTML: Bool
        if trimmedBody.isEmpty || MailText.looksLikeMarkup(trimmedBody) {
            shouldUseHTML = true
        } else if isStubPlainText(trimmedBody, html: html) {
            shouldUseHTML = true
        } else if !containsURL(trimmedBody), matchesFlattenedHTML(trimmedBody, html: html) {
            // MIMEParser / GraphProvider pre-populates `body` via `MailText.plainText(fromHTML:)` for HTML-only mail,
            // which strips all `<a href>` links and table column boundaries. Re-extract with Markdown-lite.
            shouldUseHTML = true
        } else {
            shouldUseHTML = false
        }

        if shouldUseHTML {
            let rendered = markdownLiteWithStats(fromHTML: html)
            return BodyExtraction(body: rendered.body, links: [], linksOmitted: rendered.linksOmitted)
        }

        let cleaned = normalizeWhitespace(body)
        // Diff HTML link destinations against URLs already present in `body` so a footer homepage URL
        // in plain text never suppresses an HTML-only invoice/tracking/verification button link.
        let existingURLs = extractURLs(fromPlainText: cleaned)
        let diff = extractMissingLinks(fromHTML: html, excluding: existingURLs, limit: maxSupplementaryLinks)
        return BodyExtraction(body: cleaned, links: diff.links, linksOmitted: diff.omitted)
    }

    /// Converts HTML to compact Markdown-lite preserving table rows and meaningful inline `[label](url)` links.
    static func markdownLite(fromHTML html: String) -> String {
        markdownLiteWithStats(fromHTML: html).body
    }

    static func markdownLiteWithStats(fromHTML html: String) -> (body: String, linksOmitted: Int) {
        var text = html
        text = replace(commentRegex, in: text, with: " ")
        text = replace(hiddenBlockRegex, in: text, with: " ")

        let selection = selectAnchors(inCleanedHTML: text, excluding: [], limit: maxInlineLinks)
        var emittedURLs = Set<String>()

        text = replaceMatches(anchorRegex, in: text) { match, nsText in
            let attrs = nsText.substring(with: match.range(at: 1))
            let inner = nsText.substring(with: match.range(at: 2))
            let visibleText = cleanVisibleText(fromHTML: inner)
            guard let rawHref = extractAttribute("href", in: attrs) else {
                return visibleText
            }
            let url = MailText.decodeEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
            guard selection.selectedURLs.contains(url), !emittedURLs.contains(url) else {
                return visibleText
            }
            let label = visibleText.isEmpty ? (firstMeaningfulAlt(inHTML: inner) ?? "") : visibleText
            guard !label.isEmpty else { return visibleText }
            emittedURLs.insert(url)
            if label == url || label.lowercased().hasPrefix("http://") || label.lowercased().hasPrefix("https://") {
                return url
            }
            return "[\(label)](\(url))"
        }

        // Structure breaks: keep table cell boundaries separate from row/block line breaks.
        // Image-only CTA links already preserved meaningful `<img alt>` when selected above;
        // dropped/standalone `<img>` tags are stripped so product alt text doesn't duplicate headings.
        text = replace(rowBreakRegex, in: text, with: "\n")
        text = replace(cellEndRegex, in: text, with: cellSeparator)
        text = replace(cellStartRegex, in: text, with: " ")
        text = replace(lineBreakTagRegex, in: text, with: "\n")
        text = replace(anyTagRegex, in: text, with: "")
        text = MailText.decodeEntities(text)
        text = removeInvisible(text)

        return (finalizeLines(text), selection.omitted)
    }

    /// Extracts deduplicated, prioritized HTML links whose URLs are not in `excluding`.
    static func extractMissingLinks(
        fromHTML html: String,
        excluding existingURLs: Set<String>,
        limit: Int = maxSupplementaryLinks
    ) -> (links: [ExtractedLink], omitted: Int) {
        var cleaned = replace(commentRegex, in: html, with: " ")
        cleaned = replace(hiddenBlockRegex, in: cleaned, with: " ")
        let selection = selectAnchors(inCleanedHTML: cleaned, excluding: existingURLs, limit: limit)
        return (selection.orderedLinks, selection.omitted)
    }

    /// Normalizes line endings, trims trailing line spaces, and collapses 3+ blank lines to 1 blank line.
    static func normalizeWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines: [String] = []
        var blankRun = 0
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
            if trimmed.isEmpty {
                if !lines.isEmpty {
                    blankRun += 1
                    if blankRun <= 1 {
                        lines.append("")
                    }
                }
            } else {
                blankRun = 0
                lines.append(trimmed)
            }
        }
        while lines.last == "" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Anchor Prioritization & Budgeting

    private static func selectAnchors(
        inCleanedHTML html: String,
        excluding existingURLs: Set<String>,
        limit: Int
    ) -> (selectedURLs: Set<String>, orderedLinks: [ExtractedLink], omitted: Int) {
        let ns = html as NSString
        let matches = anchorRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        let isLinkHeavyMarketing = matches.count > 20

        var seenURLs = existingURLs
        var candidates: [CandidateAnchor] = []
        for match in matches {
            let attrs = ns.substring(with: match.range(at: 1))
            let inner = ns.substring(with: match.range(at: 2))
            guard let rawHref = extractAttribute("href", in: attrs) else { continue }
            let url = MailText.decodeEntities(rawHref).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isSupportedScheme(url), !seenURLs.contains(url) else { continue }
            let label = cleanInlineLabel(fromHTML: inner)
            guard !label.isEmpty else { continue }
            guard let priority = linkPriority(label: label, url: url, isLinkHeavyMarketing: isLinkHeavyMarketing) else {
                continue
            }
            seenURLs.insert(url)
            candidates.append(CandidateAnchor(label: label, url: url, priority: priority))
        }

        guard candidates.count > limit else {
            return (
                Set(candidates.map(\.url)),
                candidates.map { ExtractedLink(text: $0.label, url: $0.url) },
                0
            )
        }

        // Pick highest-priority links first (0 = actionable, 1 = regular, 2 = unsubscribe/preferences),
        // preserving original document order among ties.
        var chosenIndices = Set<Int>()
        for tier in 0...2 {
            for (index, candidate) in candidates.enumerated() where candidate.priority == tier {
                if chosenIndices.count >= limit { break }
                chosenIndices.insert(index)
            }
            if chosenIndices.count >= limit { break }
        }

        let ordered = candidates.enumerated()
            .filter { chosenIndices.contains($0.offset) }
            .map { ExtractedLink(text: $0.element.label, url: $0.element.url) }
        return (
            Set(ordered.map(\.url)),
            ordered,
            max(candidates.count - ordered.count, 0)
        )
    }

    /// Returns nil for pure noise (social icons, privacy/terms, view-in-browser, long marketing click trackers),
    /// 0 for high-value user actions (never dropped solely due to URL length), 1 for regular links,
    /// and 2 for unsubscribe/preference links (retained when under budget).
    private static func linkPriority(label: String, url: String, isLinkHeavyMarketing: Bool) -> Int? {
        let lowerURL = url.lowercased()
        if pureNoiseLabelRegex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil {
            return nil
        }
        if pureNoiseURLRegex.firstMatch(in: lowerURL, range: NSRange(lowerURL.startIndex..., in: lowerURL)) != nil {
            return nil
        }
        if unsubscribeLabelRegex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
            || unsubscribeURLRegex.firstMatch(in: lowerURL, range: NSRange(lowerURL.startIndex..., in: lowerURL)) != nil {
            // Keep unsubscribe/preference links at lowest priority unless it's a giant promo click-tracker blast.
            if isLinkHeavyMarketing && url.count > longTrackerURLThreshold {
                return nil
            }
            return 2
        }
        let urlPath = URL(string: lowerURL)?.path ?? ""
        if highValueActionLabelRegex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
            || (!urlPath.isEmpty && highValueActionURLRegex.firstMatch(in: urlPath, range: NSRange(urlPath.startIndex..., in: urlPath)) != nil) {
            // High-value actions (invoice, tracking, verification, signing, reset, etc.) survive even with long signed URLs.
            return 0
        }
        if isLinkHeavyMarketing && url.count > longTrackerURLThreshold {
            return nil
        }
        return 1
    }

    private static func isSupportedScheme(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:") || lower.hasPrefix("tel:")
    }

    // MARK: - Heuristics

    private static func containsURL(_ text: String) -> Bool {
        text.range(of: #"https?://"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func extractURLs(fromPlainText text: String) -> Set<String> {
        let ns = text as NSString
        var urls = Set<String>()
        for match in plainURLRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            var candidate = ns.substring(with: match.range)
            while let last = candidate.last, ".,;)>]\"'".contains(last) {
                candidate.removeLast()
            }
            if !candidate.isEmpty {
                urls.insert(candidate)
            }
        }
        return urls
    }

    /// Detects placeholder `text/plain` parts like "Please view this email in an HTML-compatible client".
    private static func isStubPlainText(_ body: String, html: String) -> Bool {
        guard body.count <= 350 else { return false }
        guard stubPlainTextRegex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)) != nil else {
            return false
        }
        let htmlText = MailText.plainText(fromHTML: html)
        return htmlText.count >= 120 && Double(htmlText.count) >= Double(body.count) * 2.0
    }

    /// Checks whether `body` was already produced by `MailText.plainText(fromHTML: html)`.
    private static func matchesFlattenedHTML(_ body: String, html: String) -> Bool {
        let flattened = MailText.plainText(fromHTML: html)
        guard !flattened.isEmpty else { return false }
        if body == flattened { return true }
        return normalizeWhitespace(body) == normalizeWhitespace(flattened)
    }

    private static func cleanVisibleText(fromHTML inner: String) -> String {
        var stripped = replace(anyTagRegex, in: inner, with: " ")
        stripped = MailText.decodeEntities(stripped)
        stripped = removeInvisible(stripped)
        stripped = replace(horizontalSpacesRegex, in: stripped, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty {
            return stripped.count > 120 ? String(stripped.prefix(120)) + "…" : stripped
        }
        return ""
    }

    private static func firstMeaningfulAlt(inHTML inner: String) -> String? {
        let ns = inner as NSString
        for match in imgTagRegex.matches(in: inner, range: NSRange(location: 0, length: ns.length)) {
            if let alt = meaningfulAlt(inImgTag: ns.substring(with: match.range)) {
                return alt
            }
        }
        return nil
    }

    private static func cleanInlineLabel(fromHTML inner: String) -> String {
        let visible = cleanVisibleText(fromHTML: inner)
        if !visible.isEmpty { return visible }
        return firstMeaningfulAlt(inHTML: inner) ?? ""
    }

    private static func meaningfulAlt(inImgTag tag: String) -> String? {
        guard let raw = extractAttribute("alt", in: tag) else { return nil }
        let decoded = removeInvisible(MailText.decodeEntities(raw))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard decoded.count >= 2, decoded.count <= 80,
              decoded.contains(where: { $0.isLetter || $0.isNumber }),
              noiseAltRegex.firstMatch(in: decoded, range: NSRange(decoded.startIndex..., in: decoded)) == nil else {
            return nil
        }
        return decoded
    }

    private static func extractAttribute(_ name: String, in tagFragment: String) -> String? {
        let pattern = #"(?:^|\s)"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = tagFragment as NSString
        guard let match = regex.firstMatch(in: tagFragment, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        for group in 1...3 {
            let range = match.range(at: group)
            if range.location != NSNotFound {
                return ns.substring(with: range)
            }
        }
        return nil
    }

    /// Trims leading/trailing empty cells (so single-cell layout wrappers never get stray pipes)
    /// while preserving interior empty cells (so `Item | Discount | Total` rows keep column alignment).
    private static func finalizeLines(_ text: String) -> String {
        var lines: [String] = []
        var blankRun = 0
        for rawLine in text.components(separatedBy: .newlines) {
            var cells = rawLine
                .components(separatedBy: cellSeparator)
                .map { replace(horizontalSpacesRegex, in: $0, with: " ").trimmingCharacters(in: .whitespaces) }
            while cells.first?.isEmpty == true { cells.removeFirst() }
            while cells.last?.isEmpty == true { cells.removeLast() }
            if cells.isEmpty {
                if !lines.isEmpty {
                    blankRun += 1
                    if blankRun <= 1 {
                        lines.append("")
                    }
                }
                continue
            }
            blankRun = 0
            lines.append(cells.joined(separator: " | "))
        }
        while lines.last == "" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func removeInvisible(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x00A0, 0x2007, 0x202F:
                scalars.append(" ")
            case 0x00AD, 0x034F, 0x200B...0x200F, 0x2060...0x2064, 0xFEFF:
                continue
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    private static func replaceMatches(
        _ regex: NSRegularExpression,
        in text: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var last = 0
        for match in matches {
            if match.range.location > last {
                out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            }
            out += transform(match, ns)
            last = match.range.location + match.range.length
        }
        if last < ns.length {
            out += ns.substring(from: last)
        }
        return out
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let horizontalSpacesRegex = try! NSRegularExpression(pattern: "[ \\t\\f\\v]+")
    private static let plainURLRegex = regex(#"(?:https?|mailto|tel):[^\s<>\"'\)\]]+"#)
    private static let commentRegex = regex("<!--[\\s\\S]*?-->|<!\\[endif\\]>|<!\\[if[^>]*>")
    private static let hiddenBlockRegex = regex("<(head|style|script|title|xml|noscript)\\b[\\s\\S]*?</\\1\\s*>")
    private static let anchorRegex = regex("<a\\b([^>]*)>([\\s\\S]*?)</a\\s*>")
    private static let imgTagRegex = regex("<img\\b[^>]*>")
    private static let rowBreakRegex = regex("</?tr\\b[^>]*>")
    private static let cellEndRegex = regex("</(td|th)\\s*>")
    private static let cellStartRegex = regex("<(td|th)\\b[^>]*>")
    private static let lineBreakTagRegex = regex("<br\\s*/?>|</?(p|div|li|ul|ol|h[1-6]|table|blockquote|section|article|header|footer|center|hr)\\b[^>]*>")
    private static let anyTagRegex = regex("<[^>]+>")

    private static let stubPlainTextRegex = regex(
        #"(view|read|open|display)\b.{0,40}\b(html|browser|web\s*page|online)|html[- ]compatible|enable\s+html|requires?\s+html|does\s+not\s+support\s+html|multipart\s+message\s+in\s+mime\s+format"#
    )
    private static let pureNoiseLabelRegex = regex(
        #"^(privacy(\s+policy)?|terms(\s+of\s+(use|service))?|legal|view\s+(this\s+email\s+)?(in\s+(your\s+)?browser|online|as\s+a\s+web\s*page)|web\s+version|facebook|twitter|x|instagram|linkedin|youtube|tiktok|pinterest|reddit|threads|snapchat|app\s+store|google\s+play)$"#
    )
    private static let pureNoiseURLRegex = regex(
        #"/(privacy|terms)\b|^(https?://)?(www\.)?(facebook|twitter|x|instagram|linkedin|youtube|tiktok|pinterest)\.com(/|$)"#
    )
    private static let unsubscribeLabelRegex = regex(
        #"^(unsubscribe|opt[\s-]?out|manage\s+(your\s+)?(email\s+)?(preferences|subscriptions?)|email\s+preferences|update\s+preferences)$"#
    )
    private static let unsubscribeURLRegex = regex(
        #"/(unsubscribe|optout|opt-out|preferences)\b"#
    )
    private static let highValueActionLabelRegex = regex(
        #"\b(track|tracking|shipment|delivery|invoice|receipt|statement|download|verify|confirm|confirmation|sign(\s+in)?|log\s*in|reset|activate|approve|accept|review|cancel|refund|return|order|payment|pay\s+now|billing|ticket|boarding|check[\s-]?in|join\s+meeting|rsvp|document|security|review\s+access|manage\s+account|view\s+(order|details|status|statement|invoice|receipt|document))\b"#
    )
    private static let highValueActionURLRegex = regex(
        #"/(track|tracking|invoice|receipt|verify|confirm|sign|reset|download|order|shipment|payment|billing|approve|cancel|refund|statement|auth|oauth|magic|activate|document|ticket)\b"#
    )
    private static let noiseAltRegex = regex(
        #"^(logo|icon|image|img|photo|picture|spacer|divider|pixel|arrow|banner|header|footer|facebook|twitter|x|instagram|linkedin|youtube|tiktok|pinterest|star|rating|bullet|dot|line|check|checkmark)$"#
    )
}
