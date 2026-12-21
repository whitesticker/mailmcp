import AppKit
import SwiftUI
import WebKit

enum MailBodyDocument {
    private static let remoteContentPattern = try? NSRegularExpression(
        pattern: #"(<img[^>]+src\s*=\s*["']?\s*(https?:)?//)|(url\(\s*["']?\s*(https?:)?//)|(background\s*=\s*["']?\s*(https?:)?//)|(<link[^>]+href\s*=\s*["']?\s*(https?:)?//)"#,
        options: [.caseInsensitive]
    )
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let remoteContentCache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 256
        return cache
    }()
    private static let renderedHTMLCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 64
        return cache
    }()

    static func hasRemoteContent(_ html: String, messageID: String? = nil) -> Bool {
        let cacheKey: NSString? = messageID.map { "\($0)|\(html.utf8.count)" as NSString }
        if let cacheKey, let cached = remoteContentCache.object(forKey: cacheKey) {
            return cached.boolValue
        }
        guard let remoteContentPattern else { return true }
        let range = NSRange(html.startIndex..., in: html)
        let result = remoteContentPattern.firstMatch(in: html, range: range) != nil
        if let cacheKey {
            remoteContentCache.setObject(NSNumber(value: result), forKey: cacheKey)
        }
        return result
    }

    static func cacheKey(
        for message: MailMessage,
        allowRemoteContent: Bool,
        hidingQuotes: Bool = false,
        hideScrollbars: Bool = false
    ) -> String {
        "\(message.id)|\(allowRemoteContent ? 1 : 0)|\(hidingQuotes ? 1 : 0)|\(hideScrollbars ? 1 : 0)|\(message.bodyHTML?.utf8.count ?? -1)|\(message.body.utf8.count)"
    }

    /// With `hidingQuotes`, only what the message adds is shown when its quoted history can be recognized.
    static func html(for message: MailMessage, allowRemoteContent: Bool, hidingQuotes: Bool = false, hideScrollbars: Bool = false) -> String {
        let key = cacheKey(
            for: message,
            allowRemoteContent: allowRemoteContent,
            hidingQuotes: hidingQuotes,
            hideScrollbars: hideScrollbars
        ) as NSString
        if let cached = renderedHTMLCache.object(forKey: key) {
            return cached as String
        }
        let built: String
        if let html = message.bodyHTML, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shown = hidingQuotes ? reply(of: message) ?? html : html
            built = wrapHTML(shown, allowRemoteContent: allowRemoteContent, hideScrollbars: hideScrollbars)
        } else {
            built = wrapPlainText(hidingQuotes ? reply(of: message) ?? message.body : message.body, hideScrollbars: hideScrollbars)
        }
        renderedHTMLCache.setObject(built as NSString, forKey: key)
        return built
    }

    static func hasQuotedHistory(_ message: MailMessage) -> Bool {
        reply(of: message) != nil
    }

    private static let replyCache = NSCache<NSString, NSString>()

    /// The body without its quoted history, or nil when none is recognized; cached because views ask on every update.
    private static func reply(of message: MailMessage) -> String? {
        let html = message.bodyHTML.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let key = "\(message.id)|\(html?.count ?? -1)|\(message.body.count)" as NSString
        if let cached = replyCache.object(forKey: key) {
            return cached.length == 0 ? nil : cached as String
        }
        let reply = html.map(MailQuote.reply(inHTML:)) ?? MailQuote.reply(inPlainText: message.body)
        replyCache.setObject((reply ?? "") as NSString, forKey: key)
        return reply
    }

    private static func contentSecurityPolicy(allowRemoteContent: Bool) -> String {
        if allowRemoteContent {
            return "default-src 'none'; img-src * data:; style-src * 'unsafe-inline'; font-src * data:; media-src *"
        }
        return "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:"
    }

    private static let hiddenScrollbarCSS = """
    html, body { scrollbar-width: none; }
    ::-webkit-scrollbar { display: none; width: 0; height: 0; }
    """

    private static func wrapHTML(_ html: String, allowRemoteContent: Bool, hideScrollbars: Bool = false) -> String {
        """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy(allowRemoteContent: allowRemoteContent))">
        <meta name="color-scheme" content="light">
        <style>
        html { background: #ffffff; }
        body { margin: 16px 20px; color: #1d1d1f; font: 14px -apple-system, "Helvetica Neue", sans-serif; word-wrap: break-word; overflow-wrap: anywhere; }
        img { max-width: 100%; height: auto; }
        img[src^="cid:"] { display: none; }
        pre { white-space: pre-wrap; }
        \(hideScrollbars ? hiddenScrollbarCSS : "")
        </style>
        </head><body>
        \(html)
        </body></html>
        """
    }

    private static func wrapPlainText(_ text: String, hideScrollbars: Bool = false) -> String {
        """
        <!doctype html>
        <html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy(allowRemoteContent: false))">
        <meta name="color-scheme" content="light dark">
        <style>
        body { margin: 16px 20px; font: 13px -apple-system, "Helvetica Neue", sans-serif; line-height: 1.45; }
        .text { white-space: pre-wrap; word-wrap: break-word; overflow-wrap: anywhere; }
        a { color: -apple-system-control-accent; }
        \(hideScrollbars ? hiddenScrollbarCSS : "")
        </style>
        </head><body><div class="text">\(linkified(text))</div></body></html>
        """
    }

    private static func linkified(_ text: String) -> String {
        let source = text.isEmpty ? "(This message has no text.)" : text
        guard let detector = linkDetector else {
            return escape(source)
        }
        let ns = source as NSString
        var output = ""
        var cursor = 0
        for match in detector.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            guard let url = match.url, ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { continue }
            output += escape(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            let label = escape(ns.substring(with: match.range))
            output += "<a href=\"\(escape(url.absoluteString))\">\(label)</a>"
            cursor = match.range.location + match.range.length
        }
        output += escape(ns.substring(from: cursor))
        return output
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Invisible view placed inside `MessageReadingPane` so ⌘F can detect when focus is inside the email view
/// and scope find requests to the hosting window.
struct MessageReadingPaneMarker: NSViewRepresentable {
    static let identifier = NSUserInterfaceItemIdentifier("MailMCP.MessageReadingPane")
    var onWindowNumber: ((Int) -> Void)? = nil

    final class MarkerView: NSView {
        var onWindowNumber: ((Int) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            superview?.identifier = MessageReadingPaneMarker.identifier
            if let number = window?.windowNumber {
                onWindowNumber?(number)
            }
        }
    }

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.onWindowNumber = onWindowNumber
        DispatchQueue.main.async {
            view.superview?.identifier = Self.identifier
            if let number = view.window?.windowNumber {
                onWindowNumber?(number)
            }
        }
        return view
    }

    func updateNSView(_ nsView: MarkerView, context: Context) {
        nsView.onWindowNumber = onWindowNumber
        if nsView.superview?.identifier != Self.identifier {
            nsView.superview?.identifier = Self.identifier
        }
        if let number = nsView.window?.windowNumber {
            onWindowNumber?(number)
        }
    }
}

/// Renders untrusted mail HTML: no JavaScript, no persistent website data, remote loads blocked unless allowed, and links open in the default browser.
struct MailHTMLView: NSViewRepresentable {
    let html: String
    let allowRemoteContent: Bool
    /// Optional O(1) cache key identifying `(message, remoteContent, quoted, scrollbars)` so SwiftUI
    /// updates don't re-hash hundreds of kilobytes of HTML on every redraw.
    var contentKey: String? = nil
    /// When set, the page reports its rendered height instead of scrolling, so several bodies can stack in one
    /// scroll view (the conversation view); vertical scrolling goes to the enclosing scroll view, sideways stays here
    /// for content too wide to zoom out further.
    var onContentHeight: ((CGFloat) -> Void)? = nil
    var findQuery: String = ""
    var findMatchCase: Bool = false
    var findStepToken: Int = 0
    var findStepForward: Bool = true
    var onFindResult: ((Int, Int) -> Void)? = nil

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        guard onContentHeight == nil else { return nil }
        return proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 300))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.websiteDataStore = .nonPersistent()
        let webView = FittingWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = onContentHeight == nil
        webView.forwardsScrolling = onContentHeight != nil
        context.coordinator.onContentHeight = onContentHeight
        context.coordinator.onFindResult = onFindResult
        webView.onWidthChange = { [weak coordinator = context.coordinator, weak webView] in
            guard let coordinator, let webView else { return }
            coordinator.scheduleFit(webView, delayNs: 120_000_000)
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onContentHeight = onContentHeight
        context.coordinator.onFindResult = onFindResult
        context.coordinator.render(html: html, allowRemoteContent: allowRemoteContent, contentKey: contentKey, in: webView)
        context.coordinator.updateFind(
            query: findQuery,
            matchCase: findMatchCase,
            stepToken: findStepToken,
            forward: findStepForward,
            in: webView
        )
    }

    final class FittingWebView: WKWebView {
        var onWidthChange: (() -> Void)?
        var forwardsScrolling = false
        private var lastWidth: CGFloat = 0

        override func scrollWheel(with event: NSEvent) {
            if forwardsScrolling, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) {
                nextResponder?.scrollWheel(with: event)
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            guard abs(newSize.width - lastWidth) > 0.5 else { return }
            lastWidth = newSize.width
            onWidthChange?()
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onContentHeight: ((CGFloat) -> Void)?
        var onFindResult: ((Int, Int) -> Void)?
        private var renderedKey: Int?
        private var renderedContentKey: String?
        private var renderToken = 0
        private var fitTask: Task<Void, Never>?
        private var lastFindQuery = ""
        private var lastFindMatchCase = false
        private var lastFindStepToken = 0
        private var findTask: Task<Void, Never>?
        private var pageLoaded = false

        /// Fixed-width newsletters (often 600–700 px tables) are zoomed out to the reader's width instead of running off the edge.
        @MainActor
        func scheduleFit(_ webView: WKWebView, delayNs: UInt64) {
            fitTask?.cancel()
            fitTask = Task { @MainActor [weak webView] in
                if delayNs > 0 {
                    try? await Task.sleep(nanoseconds: delayNs)
                }
                guard !Task.isCancelled, let webView else { return }
                await Self.fit(webView)
                if let report = self.onContentHeight, let height = await Self.contentHeight(webView) {
                    report(height)
                }
            }
        }

        /// Rendered height in points: the body's CSS height plus its margins, scaled by the fit-to-width zoom. The
        /// body is measured rather than the document because the document never reports less than the current frame.
        @MainActor
        private static func contentHeight(_ webView: WKWebView) async -> CGFloat? {
            let script = """
            const body = document.body;
            if (!body) { return 0; }
            const style = getComputedStyle(body);
            return body.getBoundingClientRect().height + parseFloat(style.marginTop) + parseFloat(style.marginBottom);
            """
            guard let height = (try? await webView.callAsyncJavaScript(script, contentWorld: .defaultClient)) as? Double,
                  height > 0 else { return nil }
            return CGFloat(height * webView.pageZoom).rounded(.up)
        }

        @MainActor
        private static func fit(_ webView: WKWebView) async {
            let available = webView.bounds.width
            guard available > 0 else { return }
            // Shrinking the root to 1px makes scrollWidth report the narrowest width the content can lay out in, independent of the current zoom.
            let script = """
            const root = document.documentElement;
            const previous = root.style.width;
            root.style.width = '1px';
            const needed = root.scrollWidth;
            root.style.width = previous;
            return needed;
            """
            guard let needed = (try? await webView.callAsyncJavaScript(script, contentWorld: .defaultClient)) as? Double,
                  needed > 0 else { return }
            let zoom = min(1, max(0.5, Double(available) / needed))
            if abs(webView.pageZoom - zoom) > 0.01 {
                webView.pageZoom = zoom
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                self.pageLoaded = true
                self.scheduleFit(webView, delayNs: 0)
                if !self.lastFindQuery.isEmpty {
                    await self.applyFind(query: self.lastFindQuery, matchCase: self.lastFindMatchCase, stepDelta: 0, in: webView)
                }
            }
        }

        @MainActor
        func updateFind(query: String, matchCase: Bool, stepToken: Int, forward: Bool, in webView: WKWebView) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let queryChanged = trimmed != lastFindQuery || matchCase != lastFindMatchCase
            let stepChanged = stepToken != lastFindStepToken
            guard queryChanged || stepChanged else { return }
            lastFindQuery = trimmed
            lastFindMatchCase = matchCase
            lastFindStepToken = stepToken
            guard pageLoaded else { return }
            let delta = queryChanged ? 0 : (forward ? 1 : -1)
            findTask?.cancel()
            findTask = Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !Task.isCancelled else { return }
                await self.applyFind(query: trimmed, matchCase: matchCase, stepDelta: delta, in: webView)
            }
        }

        @MainActor
        private func applyFind(query: String, matchCase: Bool, stepDelta: Int, in webView: WKWebView) async {
            let script = """
            const query = needle;
            const caseSensitive = isCaseSensitive;
            const delta = stepDelta;
            const key = (caseSensitive ? 'C:' : 'I:') + query;
            function clearMarks() {
                const existing = Array.from(document.querySelectorAll('mark[data-mailmcp-find]'));
                for (const m of existing) {
                    const parent = m.parentNode;
                    if (!parent) continue;
                    while (m.firstChild) parent.insertBefore(m.firstChild, m);
                    parent.removeChild(m);
                }
                if (document.body) document.body.normalize();
            }
            if (!query) {
                clearMarks();
                window.__mailmcpFindIndex = 0;
                window.__mailmcpFindKey = '';
                return [0, 0];
            }
            let marks = Array.from(document.querySelectorAll('mark[data-mailmcp-find]'));
            if (window.__mailmcpFindKey !== key) {
                clearMarks();
                window.__mailmcpFindKey = key;
                window.__mailmcpFindIndex = 0;
                const searchNeedle = caseSensitive ? query : query.toLowerCase();
                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
                    acceptNode(node) {
                        const parent = node.parentElement;
                        if (!parent) return NodeFilter.FILTER_REJECT;
                        const tag = parent.tagName;
                        if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT') return NodeFilter.FILTER_REJECT;
                        if (!node.nodeValue) return NodeFilter.FILTER_REJECT;
                        const hay = caseSensitive ? node.nodeValue : node.nodeValue.toLowerCase();
                        return hay.includes(searchNeedle)
                            ? NodeFilter.FILTER_ACCEPT
                            : NodeFilter.FILTER_REJECT;
                    }
                });
                const nodes = [];
                while (walker.nextNode()) nodes.push(walker.currentNode);
                for (const textNode of nodes) {
                    const text = textNode.nodeValue || '';
                    const hay = caseSensitive ? text : text.toLowerCase();
                    let pos = 0;
                    const frag = document.createDocumentFragment();
                    while (true) {
                        const idx = hay.indexOf(searchNeedle, pos);
                        if (idx === -1) break;
                        if (idx > pos) frag.appendChild(document.createTextNode(text.slice(pos, idx)));
                        const mark = document.createElement('mark');
                        mark.setAttribute('data-mailmcp-find', '1');
                        mark.style.backgroundColor = '#ffe066';
                        mark.style.color = '#1d1d1f';
                        mark.style.borderRadius = '2px';
                        mark.style.padding = '0 1px';
                        mark.textContent = text.slice(idx, idx + query.length);
                        frag.appendChild(mark);
                        pos = idx + query.length;
                    }
                    if (pos < text.length) frag.appendChild(document.createTextNode(text.slice(pos)));
                    textNode.parentNode.replaceChild(frag, textNode);
                }
                marks = Array.from(document.querySelectorAll('mark[data-mailmcp-find]'));
            }
            if (marks.length === 0) {
                return [0, 0];
            }
            let active = (window.__mailmcpFindIndex || 0) + delta;
            active = ((active % marks.length) + marks.length) % marks.length;
            window.__mailmcpFindIndex = active;
            for (let i = 0; i < marks.length; i++) {
                marks[i].style.backgroundColor = (i === active) ? '#ff9f0a' : '#ffe066';
                marks[i].style.outline = (i === active) ? '1px solid #d97706' : 'none';
            }
            marks[active].scrollIntoView({ behavior: 'smooth', block: 'center' });
            return [marks.length, active + 1];
            """
            if let result = (try? await webView.callAsyncJavaScript(
                script,
                arguments: ["needle": query, "isCaseSensitive": matchCase, "stepDelta": stepDelta],
                contentWorld: .defaultClient
            )) as? [Int], result.count == 2 {
                onFindResult?(result[0], result[1])
            }
        }

        @MainActor
        func render(html: String, allowRemoteContent: Bool, contentKey: String? = nil, in webView: WKWebView) {
            if let contentKey {
                guard contentKey != renderedContentKey else { return }
                renderedContentKey = contentKey
                renderedKey = nil
            } else {
                var hasher = Hasher()
                hasher.combine(html)
                hasher.combine(allowRemoteContent)
                let key = hasher.finalize()
                guard key != renderedKey else { return }
                renderedKey = key
                renderedContentKey = nil
            }
            pageLoaded = false
            renderToken += 1
            let token = renderToken
            Task { @MainActor in
                let controller = webView.configuration.userContentController
                controller.removeAllContentRuleLists()
                if !allowRemoteContent, let rules = await RemoteContentBlocker.ruleList() {
                    controller.add(rules)
                }
                guard token == self.renderToken else { return }
                webView.loadHTMLString(html, baseURL: nil)
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url
            if navigationAction.navigationType == .other, url?.scheme == "about" || url == nil {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            guard navigationAction.navigationType == .linkActivated,
                  let url,
                  ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
            NSWorkspace.shared.open(url)
        }
    }
}

@MainActor
private enum RemoteContentBlocker {
    private static var cached: WKContentRuleList?

    static func ruleList() async -> WKContentRuleList? {
        if let cached { return cached }
        let rules = #"[{"trigger":{"url-filter":"^(https?|ftp|wss?)://"},"action":{"type":"block"}}]"#
        let list = await withCheckedContinuation { (continuation: CheckedContinuation<WKContentRuleList?, Never>) in
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "MailMCPBlockRemoteContent",
                encodedContentRuleList: rules
            ) { list, _ in
                continuation.resume(returning: list)
            }
        }
        cached = list
        return list
    }
}
