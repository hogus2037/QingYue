import Foundation
import Observation
import UIKit
import WebKit

/// Coordinates a shared `WKWebsiteDataStore` for both background chapter extraction and interactive human Cloudflare verification.
@MainActor
@Observable
final class WebSessionManager: NSObject {
    static let shared = WebSessionManager()

    var pendingChallengeURL: URL?
    var isFetchingBackground = false
    private(set) var isInteractiveChallengeActive = false

    private var hiddenWebView: WKWebView?
    private var activeContinuation: CheckedContinuation<(html: String, finalURL: URL), Error>?
    private var timeoutTask: Task<Void, Never>?
    private var idleCleanupTask: Task<Void, Never>?
    private var backgroundObserver: NSObjectProtocol?

    private struct QueuedRequest {
        let url: URL
        let timeoutSeconds: Double
        let continuation: CheckedContinuation<(html: String, finalURL: URL), Error>
    }
    private var pendingQueue: [QueuedRequest] = []
    private var isProcessingQueue = false

    override init() {
        super.init()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidEnterBackground()
            }
        }
    }

    /// Returns true when the shared WebView cookie store already holds a `cf_clearance` cookie for this host
    /// (i.e. the user completed the site's verification earlier in this session).
    func hasClearanceCookie(for url: URL) async -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return cookies.contains { cookie in
            guard cookie.name == "cf_clearance" else { return false }
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
    }

    func makeSharedConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        // Keep the native iOS WebKit User-Agent untouched: appending `Version/x.y Safari/604.1`
        // via `applicationNameForUserAgent` puts `Version/` *after* `Mobile/15E148` (non-standard order)
        // which Cloudflare Turnstile flags as an incompatible browser/extension configuration.
        return config
    }

    /// Strips ephemeral Cloudflare challenge query parameters (`__cf_chl_*`) so the visible
    /// verification sheet starts a clean challenge session instead of replaying a stale token.
    nonisolated static func sanitizedChallengeURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems, !queryItems.isEmpty else {
            return url
        }
        let filtered = queryItems.filter { item in
            let name = item.name.lowercased()
            return !name.hasPrefix("__cf_chl_") && name != "cf_chl_tk"
        }
        guard filtered.count != queryItems.count else { return url }
        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.url ?? url
    }

    /// Pauses background off-screen WebView fetches while an interactive verification sheet is open
    /// so background requests do not contend with Cloudflare Turnstile's session/cookies.
    func beginInteractiveChallenge() {
        isInteractiveChallengeActive = true
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        if !isProcessingQueue {
            releaseHiddenWebView()
        }
    }

    /// Resumes any queued background WebView fetches once the interactive verification sheet closes.
    func endInteractiveChallenge() {
        guard isInteractiveChallengeActive else { return }
        isInteractiveChallengeActive = false
        pumpQueueIfNeeded()
    }

    /// Loads `url` in an attached off-screen WebView sharing the same cookie jar as the visible browser.
    /// Requests are serialized so foreground chapter loads and background preloads never cancel each other.
    /// Set `highPriority: true` for user-initiated chapter turns so they jump ahead of preloads.
    func fetchHTML(url: URL, timeoutSeconds: Double = 22, highPriority: Bool = false) async throws -> (html: String, finalURL: URL) {
        try await withCheckedThrowingContinuation { continuation in
            let req = QueuedRequest(url: url, timeoutSeconds: timeoutSeconds, continuation: continuation)
            if highPriority {
                pendingQueue.insert(req, at: 0)
            } else {
                pendingQueue.append(req)
            }
            pumpQueueIfNeeded()
        }
    }

    private func pumpQueueIfNeeded() {
        guard !isInteractiveChallengeActive, !isProcessingQueue, !pendingQueue.isEmpty else { return }
        let next = pendingQueue.removeFirst()
        isProcessingQueue = true
        isFetchingBackground = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await self.performSingleFetch(url: next.url, timeoutSeconds: next.timeoutSeconds)
                next.continuation.resume(returning: result)
            } catch {
                next.continuation.resume(throwing: error)
            }
            self.isProcessingQueue = false
            self.isFetchingBackground = !self.pendingQueue.isEmpty
            if self.pendingQueue.isEmpty {
                self.scheduleIdleCleanup()
            } else {
                self.pumpQueueIfNeeded()
            }
        }
    }

    private func performSingleFetch(url: URL, timeoutSeconds: Double) async throws -> (html: String, finalURL: URL) {
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        timeoutTask?.cancel()
        let webView = ensureHiddenWebView()

        return try await withCheckedThrowingContinuation { continuation in
            self.activeContinuation = continuation
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            webView.load(req)

            self.timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self, let cont = self.activeContinuation else { return }
                self.activeContinuation = nil
                webView.stopLoading()
                cont.resume(throwing: FetchError.extractionFailed("页面加载超时"))
            }
        }
    }

    func presentChallenge(for url: URL) {
        pendingChallengeURL = url
    }

    func dismissChallenge() {
        pendingChallengeURL = nil
    }

    /// Generic JS extractor for any already-loaded WKWebView (used by the built-in Browser's "原生阅读" button).
    func extractChapterFromLoadedWebView(_ webView: WKWebView) async throws -> ExtractedChapter {
        let script = """
        (function() {
            const titleEl = document.querySelector('.txtnav h1, #txtnav h1, .bookname h1, h1.title, h1, .chapter-title, #chaptertitle');
            const title = (titleEl ? titleEl.innerText : document.title || '').trim();

            const candidates = [
                '#txtcontent0', '.txtnav', '#txtnav', '#content', '.content',
                '#chaptercontent', '.read-content', '#BookText', 'article', '.post-content'
            ];
            let bodyNode = null;
            for (const sel of candidates) {
                const el = document.querySelector(sel);
                if (el && (el.innerText || '').trim().length > 120) {
                    bodyNode = el.cloneNode(true);
                    break;
                }
            }
            if (!bodyNode) {
                let best = null;
                let bestLen = 0;
                document.querySelectorAll('div, article, main').forEach(el => {
                    const len = (el.innerText || '').trim().length;
                    if (len > bestLen && el.querySelectorAll('div').length < 18) {
                        bestLen = len;
                        best = el;
                    }
                });
                bodyNode = best ? best.cloneNode(true) : document.body.cloneNode(true);
            }

            bodyNode.querySelectorAll('script, style, noscript, iframe, ins, h1, button, nav, footer, .page1, .txtinfo, .txtad, .contentadv, .hide720, .tools, .bottom, .share, .ad, .ads, .adv, div[id^="txtright"]').forEach(n => n.remove());
            const html = bodyNode.innerHTML || '';
            const currentHref = location.href.split('#')[0];

            function normalizeHref(raw) {
                if (!raw) return null;
                const trimmed = String(raw).trim();
                if (!trimmed || trimmed.startsWith('#') || trimmed.toLowerCase().startsWith('javascript:')) return null;
                try {
                    const resolved = new URL(trimmed, location.href).href;
                    if (resolved.split('#')[0] === currentHref) return null;
                    return resolved;
                } catch (e) {
                    return null;
                }
            }

            function findBySelectors(selectors) {
                for (const sel of selectors) {
                    const el = document.querySelector(sel);
                    if (el) {
                        const href = normalizeHref(el.getAttribute('href') || el.href);
                        if (href) return href;
                    }
                }
                return null;
            }

            function findLink(keywords) {
                const navLinks = Array.from(document.querySelectorAll('.page1 a[href], .bottem a[href], .bottem1 a[href], .bottem2 a[href], .read-nav a[href], .chapter-nav a[href], .prenext a[href], nav a[href]'));
                const allLinks = Array.from(document.querySelectorAll('a[href]'));
                for (const pool of [navLinks, allLinks]) {
                    for (const kw of keywords) {
                        const found = pool.find(a => {
                            const txt = (a.innerText || '').trim();
                            return txt.length > 0 && txt.length <= 24 && txt.includes(kw);
                        });
                        if (found) {
                            const href = normalizeHref(found.getAttribute('href') || found.href);
                            if (href) return href;
                        }
                    }
                }
                return null;
            }

            function findScriptVar(regex) {
                const scripts = Array.from(document.querySelectorAll('script'));
                for (const s of scripts) {
                    const m = (s.textContent || '').match(regex);
                    if (m && m[1]) {
                        const href = normalizeHref(m[1]);
                        if (href) return href;
                    }
                }
                return null;
            }

            const prevUrl = findBySelectors(['a[rel="prev"]', 'link[rel="prev"]', 'a#prev', 'a#pb_prev', 'a#pt_prev', 'a.prev', 'a.prev_page'])
                || findLink(['上一章', '上一頁', '上一页', '上一節', '上一节', '上頁', '上页', '前一章', 'Prev'])
                || findScriptVar(/(?:prev_page|prevpage|prev_url|prevUrl|prevChapter|preview_page)\\s*[:=]\\s*['"]([^'"]+)['"]/i);

            const nextUrl = findBySelectors(['a[rel="next"]', 'link[rel="next"]', 'a#next', 'a#pb_next', 'a#pt_next', 'a.next', 'a.next_page'])
                || findLink(['下一章', '下一頁', '下一页', '下一節', '下一节', '下頁', '下页', '後一章', '后一章', 'Next'])
                || findScriptVar(/(?:next_page|nextpage|next_url|nextUrl|nextChapter)\\s*[:=]\\s*['"]([^'"]+)['"]/i);

            const tocUrl = findLink(['完整目錄', '完整目录', '目錄', '目录', '章節列表', '章节列表', '章節目錄', '章节目录']);
            const bookInfoUrl = findLink(['返回書頁', '返回书页', '書頁', '书页', '書籍詳情', '书籍详情']) || tocUrl;

            const bookTitleMeta = document.querySelector('meta[property="og:novel:book_name"], meta[property="og:title"]');
            const bookTitle = bookTitleMeta ? bookTitleMeta.getAttribute('content') : null;

            const authorMeta = document.querySelector('meta[property="og:novel:author"], meta[name="author"]');
            let author = authorMeta ? authorMeta.getAttribute('content') : null;
            if (!author) {
                const authorEl = document.querySelector('.txtinfo a[href*="author"], .booknav2 a[href*="author"], .author a, .author');
                if (authorEl) author = (authorEl.innerText || '').trim();
            }
            if (!author) {
                const infoEl = document.querySelector('.txtinfo, .booknav2, #info');
                const m = ((infoEl ? infoEl.innerText : '') || '').match(/作者\\s*[:：]\\s*([^\\s/|,，。]{1,24})/);
                if (m && m[1]) author = m[1].trim();
            }

            const coverMeta = document.querySelector('meta[property="og:image"], meta[property="og:novel:cover"]');
            let coverUrl = coverMeta ? normalizeHref(coverMeta.getAttribute('content')) : null;
            if (!coverUrl) {
                const coverImg = document.querySelector('.bookimg2 img, #fmimg img, .cover img, .book-cover img');
                if (coverImg) {
                    coverUrl = normalizeHref(coverImg.getAttribute('data-src') || coverImg.getAttribute('data-original') || coverImg.getAttribute('src'));
                }
            }

            return JSON.stringify({
                title: title,
                html: html,
                prevUrl: prevUrl,
                nextUrl: nextUrl,
                tocUrl: tocUrl,
                bookInfoUrl: bookInfoUrl,
                bookTitle: bookTitle,
                author: author,
                coverUrl: coverUrl
            });
        })();
        """

        let raw = try await webView.evaluateJavaScript(script)
        guard let jsonStr = raw as? String,
              let data = jsonStr.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.extractionFailed("无法从当前网页提取章节结构")
        }

        let html = dict["html"] as? String ?? ""
        let body = TextCleaner.extractParagraphsFromHTML(html)
        guard !body.isEmpty else {
            throw FetchError.emptyContent
        }

        return ExtractedChapter(
            title: (dict["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            body: body,
            prevUrl: dict["prevUrl"] as? String,
            nextUrl: dict["nextUrl"] as? String,
            tocUrl: dict["tocUrl"] as? String,
            bookTitle: dict["bookTitle"] as? String,
            author: (dict["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            coverUrl: dict["coverUrl"] as? String,
            bookInfoUrl: dict["bookInfoUrl"] as? String
        )
    }

    /// Fetches image binary data inside the shared WebView context (useful when image host requires CF clearance).
    func fetchImageData(url: URL) async -> Data? {
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        defer {
            if !isProcessingQueue && pendingQueue.isEmpty {
                scheduleIdleCleanup()
            }
        }
        let webView = ensureHiddenWebView()
        let escaped = url.absoluteString.replacingOccurrences(of: "'", with: "\\'")
        let js = """
        const res = await fetch('\(escaped)', { credentials: 'include' });
        if (!res.ok) return null;
        const buf = await res.arrayBuffer();
        const bytes = new Uint8Array(buf);
        let binary = '';
        const chunk = 0x8000;
        for (let i = 0; i < bytes.length; i += chunk) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
        }
        return btoa(binary);
        """
        guard let base64 = try? await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .page) as? String,
              !base64.isEmpty else {
            return nil
        }
        return Data(base64Encoded: base64)
    }

    private func ensureHiddenWebView() -> WKWebView {
        if let hiddenWebView {
            attachToWindowIfNeeded(hiddenWebView)
            return hiddenWebView
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: makeSharedConfiguration())
        webView.navigationDelegate = self
        webView.alpha = 0.001
        webView.isUserInteractionEnabled = false
        attachToWindowIfNeeded(webView)
        self.hiddenWebView = webView
        return webView
    }

    /// Stops any lingering page timers/ads in the off-screen WebView once idle,
    /// then tears down the WebView process completely after a short grace period.
    /// Cookies stay safe in `WKWebsiteDataStore.default()`.
    private func scheduleIdleCleanup() {
        idleCleanupTask?.cancel()
        idleCleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled, !self.isProcessingQueue, self.pendingQueue.isEmpty else { return }
            self.blankHiddenWebView()

            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, !self.isProcessingQueue, self.pendingQueue.isEmpty else { return }
            self.releaseHiddenWebView()
        }
    }

    private func blankHiddenWebView() {
        guard let webView = hiddenWebView else { return }
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func releaseHiddenWebView() {
        idleCleanupTask?.cancel()
        idleCleanupTask = nil
        guard let webView = hiddenWebView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
        hiddenWebView = nil
    }

    private func handleAppDidEnterBackground() {
        guard !isProcessingQueue && pendingQueue.isEmpty else { return }
        releaseHiddenWebView()
    }

    private func attachToWindowIfNeeded(_ webView: WKWebView) {
        guard webView.superview == nil else { return }
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first
        if let window = keyWindow {
            window.insertSubview(webView, at: 0)
        }
    }
}

extension WebSessionManager: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in
            guard let self, self.activeContinuation != nil else { return }

            // Allow short client-side scripts (e.g., delayed body rendering or JS redirects) to settle.
            var html = ""
            var finalURL = webView.url ?? URL(string: "about:blank")!
            for attempt in 0..<6 {
                if self.activeContinuation == nil { return }
                finalURL = webView.url ?? finalURL
                if let rawHTML = try? await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String {
                    html = rawHTML
                }
                if HTTPExecutor.looksLikeHardBlock(html: html) {
                    break
                }
                if HTTPExecutor.looksLikeCloudflareChallenge(html: html) {
                    // Wait briefly once in case an automatic JS turnstile passes on its own with existing cookie.
                    if attempt < 2 {
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    break
                }
                if html.count > 1200 {
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }

            guard let continuation = self.activeContinuation else { return }
            self.timeoutTask?.cancel()
            self.activeContinuation = nil

            if HTTPExecutor.looksLikeHardBlock(html: html) {
                continuation.resume(throwing: FetchError.blocked)
            } else if HTTPExecutor.looksLikeCloudflareChallenge(html: html) {
                continuation.resume(throwing: FetchError.cloudflareChallenge(finalURL))
            } else {
                continuation.resume(returning: (html, finalURL))
            }
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.activeContinuation else { return }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            self.timeoutTask?.cancel()
            self.activeContinuation = nil
            continuation.resume(throwing: error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, let continuation = self.activeContinuation else { return }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            self.timeoutTask?.cancel()
            self.activeContinuation = nil
            continuation.resume(throwing: error)
        }
    }
}
