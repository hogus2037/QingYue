import Foundation
import SwiftSoup

enum TextCleaner {
    /// Converts Traditional Chinese to Simplified Chinese using built-in ICU transform (zero external dependency).
    static func convertTraditionalToSimplified(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, "Hant-Hans" as CFString, false)
        return mutable as String
    }

    /// Extracts clean multi-paragraph plain text from an HTML fragment.
    static func extractParagraphsFromHTML(_ html: String) -> String {
        guard !html.isEmpty else { return "" }
        do {
            let doc = try SwiftSoup.parseBodyFragment(html)
            try doc.select("script, style, noscript, iframe, ins, button, nav, footer, .page1, .txtinfo, .txtad, .contentadv, .hide720, .tools, .bottom, .share, .ads, .ad, .adv, div[id^='txtright'], [style*='display:none'], [style*='display: none']").remove()

            // Convert <br> and block elements to explicit newline markers before reading text.
            var normalized = try doc.body()?.html() ?? html
            normalized = normalized.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            normalized = normalized.replacingOccurrences(of: #"(?i)</(p|div|li|h[1-6]|blockquote)>"#, with: "\n", options: .regularExpression)
            normalized = normalized.replacingOccurrences(of: #"(?i)<(p|div)[^>]*>"#, with: "\n", options: .regularExpression)

            let parsed = try SwiftSoup.parseBodyFragment(normalized)
            let rawText = try parsed.body()?.text(trimAndNormaliseWhitespace: false) ?? normalized
            return normalizeParagraphs(rawText)
        } catch {
            return normalizeParagraphs(html)
        }
    }

    /// Generic full-page HTML chapter body extractor fallback (for sites without an explicit Legado rule or changed DOM).
    static func extractMainBodyFromHTML(_ fullHTML: String) -> String {
        guard !fullHTML.isEmpty else { return "" }
        do {
            let doc = try SwiftSoup.parse(fullHTML)
            let selectors = [
                "#txtcontent0", ".txtnav", "#txtnav", "#content", ".content",
                "#chaptercontent", ".read-content", "article", ".post-content", "#BookText"
            ]
            for sel in selectors {
                if let el = try doc.select(sel).first() {
                    let clone = el.copy() as? Element ?? el
                    try clone.select("script, style, noscript, iframe, ins, h1, button, nav, footer, .page1, .txtinfo, .tools, .bottom, .ad, .ads, .adv").remove()
                    let text = extractParagraphsFromHTML(try clone.html())
                    if text.count >= 80 {
                        return text
                    }
                }
            }
            // Fallback: pick container with longest text
            var bestHTML = ""
            var bestLen = 0
            for el in try doc.select("div, article, main").array() {
                let childDivs = (try? el.select("div").size()) ?? 0
                if childDivs >= 18 { continue }
                let textLen = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count
                if textLen > bestLen {
                    bestLen = textLen
                    bestHTML = (try? el.html()) ?? ""
                }
            }
            if bestLen >= 80 {
                return extractParagraphsFromHTML(bestHTML)
            }
            return extractParagraphsFromHTML(fullHTML)
        } catch {
            return extractParagraphsFromHTML(fullHTML)
        }
    }

    /// Generic full-page HTML chapter title extractor fallback.
    static func extractTitleFromHTML(_ fullHTML: String) -> String {
        guard !fullHTML.isEmpty else { return "" }
        do {
            let doc = try SwiftSoup.parse(fullHTML)
            for sel in [".txtnav h1", "#txtnav h1", ".bookname h1", "h1.title", "h1", ".chapter-title", "#chaptertitle"] {
                if let text = try doc.select(sel).first()?.text().trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    return text
                }
            }
            return (try doc.title()).components(separatedBy: CharacterSet(charactersIn: "-_|")).first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } catch {
            return ""
        }
    }

    /// Generic full-page HTML prev/next/toc link extractor fallback (supports Simplified/Traditional Chinese & JS vars).
    static func extractNavigationLinks(fromHTML fullHTML: String, baseUrl: String) -> (prevUrl: String?, nextUrl: String?, tocUrl: String?) {
        guard !fullHTML.isEmpty else { return (nil, nil, nil) }
        let normalizedCurrent = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)

        func isValidTarget(_ href: String) -> String? {
            let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("#"),
                  !trimmed.lowercased().hasPrefix("javascript:"),
                  !trimmed.lowercased().hasPrefix("mailto:") else { return nil }
            let resolved = LegadoRequestSpec.resolveURL(trimmed, baseUrl: normalizedCurrent)
            guard !resolved.isEmpty, resolved != normalizedCurrent else { return nil }
            return resolved
        }

        var prevUrl: String?
        var nextUrl: String?
        var tocUrl: String?

        do {
            let doc = try SwiftSoup.parse(fullHTML, normalizedCurrent)

            // 1. Check explicit rel / id / class attributes first
            for sel in ["a[rel=next]", "link[rel=next]", "a#next", "a#pb_next", "a#pt_next", "a.next", "a.next_page"] {
                if let href = try doc.select(sel).first()?.attr("href"), let valid = isValidTarget(href) {
                    nextUrl = valid
                    break
                }
            }
            for sel in ["a[rel=prev]", "link[rel=prev]", "a#prev", "a#pb_prev", "a#pt_prev", "a.prev", "a.prev_page"] {
                if let href = try doc.select(sel).first()?.attr("href"), let valid = isValidTarget(href) {
                    prevUrl = valid
                    break
                }
            }

            // 2. Search navigation containers first, then all <a> links
            let navLinks = (try? doc.select(".page1 a[href], .bottem a[href], .bottem1 a[href], .bottem2 a[href], .read-nav a[href], .chapter-nav a[href], .prenext a[href], nav a[href]").array()) ?? []
            let allLinks = (try? doc.select("a[href]").array()) ?? []
            let orderedPools = [navLinks, allLinks]

            let nextKeywords = ["下一章", "下一頁", "下一页", "下一節", "下一节", "下頁", "下页", "後一章", "后一章", "Next"]
            let prevKeywords = ["上一章", "上一頁", "上一页", "上一節", "上一节", "上頁", "上页", "前一章", "Prev"]
            let tocKeywords = ["目錄", "目录", "章節列表", "章节列表", "返回書頁", "返回书页", "章節目錄", "章节目录"]

            for pool in orderedPools {
                for a in pool {
                    let text = ((try? a.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, text.count <= 24 else { continue }
                    guard let href = try? a.attr("href"), let valid = isValidTarget(href) else { continue }

                    if nextUrl == nil, nextKeywords.contains(where: { text.localizedCaseInsensitiveContains($0) }) {
                        nextUrl = valid
                    }
                    if prevUrl == nil, prevKeywords.contains(where: { text.localizedCaseInsensitiveContains($0) }) {
                        prevUrl = valid
                    }
                    if tocUrl == nil, tocKeywords.contains(where: { text.localizedCaseInsensitiveContains($0) }) {
                        tocUrl = valid
                    }
                }
                if prevUrl != nil && nextUrl != nil { break }
            }
        } catch {
            // Fall through to script regex scan
        }

        // 3. Fallback: scan inline JS variables such as `next_page = "..."`, `nextUrl: "..."`, `prev_page = "..."`
        if nextUrl == nil {
            let patterns = [
                #"(?i)(?:next_page|nextpage|next_url|nextUrl|nextChapter)\s*[:=]\s*['"]([^'"]+)['"]"#
            ]
            for p in patterns {
                if let match = firstRegexCapture(pattern: p, in: fullHTML), let valid = isValidTarget(match) {
                    nextUrl = valid
                    break
                }
            }
        }
        if prevUrl == nil {
            let patterns = [
                #"(?i)(?:prev_page|prevpage|prev_url|prevUrl|prevChapter|preview_page)\s*[:=]\s*['"]([^'"]+)['"]"#
            ]
            for p in patterns {
                if let match = firstRegexCapture(pattern: p, in: fullHTML), let valid = isValidTarget(match) {
                    prevUrl = valid
                    break
                }
            }
        }

        // 4. Reject nav links that actually point to TOC, book detail, end/prompt pages, or site root
        if let n = nextUrl, isLikelyNonChapterURL(n, currentChapterUrl: normalizedCurrent, tocUrl: tocUrl, bookUrl: nil, sourceUrl: nil) {
            nextUrl = nil
        }
        if let p = prevUrl, isLikelyNonChapterURL(p, currentChapterUrl: normalizedCurrent, tocUrl: tocUrl, bookUrl: nil, sourceUrl: nil) {
            prevUrl = nil
        }

        return (prevUrl, nextUrl, tocUrl)
    }

    /// Returns `true` when `candidate` clearly points to a non-chapter page (TOC, book info, end page, site root, etc.).
    static func isLikelyNonChapterURL(
        _ candidate: String,
        currentChapterUrl: String?,
        tocUrl: String?,
        bookUrl: String?,
        sourceUrl: String?
    ) -> Bool {
        func normalize(_ raw: String?) -> String? {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            if let hashIdx = s.firstIndex(of: "#") { s = String(s[..<hashIdx]) }
            while s.hasSuffix("/") && s.count > 8 { s.removeLast() }
            return s.lowercased()
        }

        guard let normCandidate = normalize(candidate),
              let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return true
        }

        // Exact match with known non-chapter pages or current page
        for known in [currentChapterUrl, tocUrl, bookUrl, sourceUrl] {
            if let normKnown = normalize(known), normCandidate == normKnown {
                return true
            }
        }

        let path = url.path.lowercased()
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        // Site root or index/catalog/end/account/search pages
        if trimmedPath.isEmpty { return true }
        let nonChapterSuffixes = [
            "/index.html", "/index.htm", "/index.php", "/index",
            "/end.html", "/end.htm", "/end",
            "/last.html", "/last",
            "/list.html", "/list",
            "/catalog.html", "/catalog",
            "/dir.html", "/dir",
            "/chapters", "/chapterlist",
            "/bookshelf", "/bookcase", "/login", "/register", "/search"
        ]
        if nonChapterSuffixes.contains(where: { path == $0 || path.hasSuffix($0) }) {
            return true
        }

        // Matches book detail page pattern like `/book/12345.html`, `/book/12345`, `/novel/12345.html`, `/info/12345.html`
        let detailPatterns = [
            #"^/(?:book|novel|info|shu|xiaoshuo|biquge|mulu)/\d+(?:\.html?)?/?$"#,
            #"^/book/\d+/index(?:\.html?)?$"#,
            #"^/ajax_novels/chapterlist/"#
        ]
        for pattern in detailPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: path, range: NSRange(location: 0, length: (path as NSString).length)) != nil {
                return true
            }
        }

        return false
    }

    /// Extracts book title, author, cover URL, intro, and full TOC link from a book detail or chapter page HTML.
    static func extractBookMetadata(fromHTML fullHTML: String, baseUrl: String) -> ExtractedBookMetadata {
        guard !fullHTML.isEmpty else { return ExtractedBookMetadata() }
        var meta = ExtractedBookMetadata()

        func cleanField(_ raw: String?) -> String? {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            s = s.replacingOccurrences(of: #"^(作者|作\s*者|著|Author)\s*[:：]\s*"#, with: "", options: .regularExpression)
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }

        func validImageURL(_ raw: String?) -> String? {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty,
                  !s.hasPrefix("data:"),
                  !s.lowercased().contains("logo"),
                  !s.lowercased().contains("avatar"),
                  !s.lowercased().contains("default_avatar") else { return nil }
            return LegadoRequestSpec.resolveURL(s, baseUrl: baseUrl)
        }

        do {
            let doc = try SwiftSoup.parse(fullHTML, baseUrl)

            // 1. OpenGraph & novel meta tags (highest accuracy across common web templates)
            if let v = try doc.select("meta[property='og:novel:book_name']").first()?.attr("content"), let c = cleanField(v) {
                meta.title = c
            } else if let v = try doc.select("meta[property='og:title']").first()?.attr("content"), let c = cleanField(v) {
                meta.title = c.components(separatedBy: CharacterSet(charactersIn: "-_|")).first?.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if let v = try doc.select("meta[property='og:novel:author']").first()?.attr("content"), let c = cleanField(v) {
                meta.author = c
            } else if let v = try doc.select("meta[name='author']").first()?.attr("content"), let c = cleanField(v) {
                meta.author = c
            }

            if let v = try doc.select("meta[property='og:image']").first()?.attr("content"), let url = validImageURL(v) {
                meta.coverUrl = url
            } else if let v = try doc.select("meta[property='og:novel:cover']").first()?.attr("content"), let url = validImageURL(v) {
                meta.coverUrl = url
            }

            if let v = try doc.select("meta[property='og:description']").first()?.attr("content"), let c = cleanField(v) {
                meta.intro = c
            } else if let v = try doc.select("meta[name='description']").first()?.attr("content"), let c = cleanField(v) {
                meta.intro = c
            }

            // 2. Generic DOM selectors fallback (`.booknav2`, `.bookimg2`, `#info`, `#fmimg`, etc.)
            if meta.title == nil {
                for sel in [".booknav2 h1 a", ".booknav2 h1", "#info h1", ".book-info h1", ".book_info h1", ".detail h1"] {
                    if let t = try doc.select(sel).first()?.text(), let c = cleanField(t) {
                        meta.title = c
                        break
                    }
                }
            }

            if meta.author == nil {
                for sel in [
                    ".booknav2 a[href*='author']",
                    ".booknav2 p a",
                    ".txtinfo a[href*='author']",
                    "#info a[href*='author']",
                    ".book-info .author",
                    ".author a",
                    ".author"
                ] {
                    if let t = try doc.select(sel).first()?.text(), let c = cleanField(t), c.count <= 32 {
                        meta.author = c
                        break
                    }
                }
            }

            if meta.author == nil {
                // Text regex scan inside info header blocks
                let infoText = (try? doc.select(".booknav2, .txtinfo, #info, .book-info, .book_info, .detail").text()) ?? ""
                if let matched = firstRegexCapture(pattern: #"作者\s*[:：]\s*([^\s/|,，。<>]{1,24})"#, in: infoText) {
                    meta.author = cleanField(matched)
                }
            }

            if meta.coverUrl == nil {
                for sel in [
                    ".bookimg2 img",
                    ".book-img img",
                    ".book_img img",
                    "#fmimg img",
                    ".cover img",
                    ".book-cover img",
                    "img.cover",
                    "img[src*='/files/article/image/']",
                    "img[src*='cover']"
                ] {
                    if let img = try doc.select(sel).first() {
                        let dataSrc = (try? img.attr("data-src")) ?? ""
                        let dataOrig = (try? img.attr("data-original")) ?? ""
                        let src = (try? img.attr("src")) ?? ""
                        if let resolved = validImageURL(dataSrc) ?? validImageURL(dataOrig) ?? validImageURL(src) {
                            meta.coverUrl = resolved
                            break
                        }
                    }
                }
            }

            if meta.intro == nil {
                for sel in [".navtxt", "#intro", ".book-intro", ".intro"] {
                    if let t = try doc.select(sel).first()?.text(), let c = cleanField(t), c.count >= 12 {
                        meta.intro = c
                        break
                    }
                }
            }

            // 3. Detect explicit "Full TOC" link (e.g. "完整目錄" -> /book/<id>/index.html)
            let tocKeywords = ["完整目錄", "完整目录", "全部章節", "全部章节", "章節目錄", "章节目录", "查看目錄", "查看目录", "目錄", "目录"]
            for a in try doc.select("a[href]").array() {
                let text = ((try? a.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, text.count <= 16 else { continue }
                if tocKeywords.contains(where: { text.contains($0) }),
                   let href = try? a.attr("href"),
                   !href.isEmpty, !href.hasPrefix("#"), !href.lowercased().hasPrefix("javascript:") {
                    let resolved = LegadoRequestSpec.resolveURL(href, baseUrl: baseUrl)
                    if resolved != baseUrl {
                        meta.tocUrl = resolved
                        break
                    }
                }
            }
        } catch {
            return meta
        }

        return meta
    }

    /// Generic full TOC extractor for HTML chapter listing pages.
    /// Supports `li[data-num]` numeric ascending sort,
    /// filters out site nav/footer links, and deduplicates while preserving chapter order.
    static func extractFullToc(fromHTML fullHTML: String, baseUrl: String) -> [TocChapterItem] {
        guard !fullHTML.isEmpty else { return [] }
        do {
            let doc = try SwiftSoup.parse(fullHTML, baseUrl)

            // 0. Fast-path: `li[data-num]` (some AJAX chapter lists return chapters out of order with numeric `data-num`)
            let dataNumItems = try doc.select("li[data-num]").array()
            if dataNumItems.count >= 2 {
                let sorted = dataNumItems.sorted { lhs, rhs in
                    let ln = Int((try? lhs.attr("data-num")) ?? "") ?? Int.max
                    let rn = Int((try? rhs.attr("data-num")) ?? "") ?? Int.max
                    return ln < rn
                }
                var items: [TocChapterItem] = []
                var seen = Set<String>()
                for li in sorted {
                    guard let a = try? li.select("a[href]").first() else { continue }
                    let title = ((try? a.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty, let href = try? a.attr("href"), !href.isEmpty, !href.hasPrefix("#") else { continue }
                    let resolved = LegadoRequestSpec.resolveURL(href, baseUrl: baseUrl)
                    guard !seen.contains(resolved) else { continue }
                    seen.insert(resolved)
                    items.append(TocChapterItem(title: title, url: resolved))
                }
                if !items.isEmpty {
                    return items
                }
            }

            // Extract book numeric id if present (e.g., `/book/82888`, `/txt/82888/`, `/chapterlist/82888.html`)
            let bookNumericId = firstRegexCapture(pattern: #"/(?:book|txt|novel|read|chapterlist)/(\d+)"#, in: baseUrl)

            func collect(from elements: [Element], requireBookId: Bool) -> [TocChapterItem] {
                var items: [TocChapterItem] = []
                var seen = Set<String>()
                let skipLabels = Set(["上一章", "下一章", "上一頁", "下一頁", "上一页", "下一页", "目錄", "目录", "首頁", "首页", "書架", "书架", "返回書頁", "返回书页", "完整目錄", "完整目录", "加入書架", "加入书架", "開始閱讀", "开始阅读"])

                for a in elements {
                    let title = ((try? a.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty, title.count <= 80, !skipLabels.contains(title) else { continue }
                    guard let href = try? a.attr("href"),
                          !href.isEmpty,
                          !href.hasPrefix("#"),
                          !href.lowercased().hasPrefix("javascript:") else { continue }

                    let resolved = LegadoRequestSpec.resolveURL(href, baseUrl: baseUrl)
                    guard resolved != baseUrl, !seen.contains(resolved) else { continue }

                    if requireBookId, let bid = bookNumericId {
                        // Chapter links commonly follow `/txt/<bid>/<chapterId>` or `/<bid>/<chapterId>.html`
                        let matchesBookPath = resolved.contains("/txt/\(bid)/")
                            || resolved.contains("/\(bid)/")
                            || resolved.contains("bookid=\(bid)")
                        guard matchesBookPath else { continue }
                    }

                    seen.insert(resolved)
                    items.append(TocChapterItem(title: title, url: resolved))
                }
                return items
            }

            // 1. Try known full-TOC containers first (prefer the one yielding the most chapters)
            let containerSelectors = [
                "#allchapter a[href]",
                ".allchapter a[href]",
                "#chapterlist a[href]",
                ".chapterlist a[href]",
                "#list dd a[href]",
                ".listmain dd a[href]",
                ".qustime li a[href]",
                "ul.chapters li a[href]",
                "#ul_all_chapters li a[href]",
                ".catalog li a[href]",
                "ul li a[href]"
            ]

            var best: [TocChapterItem] = []
            for sel in containerSelectors {
                let anchors = (try? doc.select(sel).array()) ?? []
                guard anchors.count >= 5 else { continue }
                let candidate = bookNumericId != nil
                    ? collect(from: anchors, requireBookId: true)
                    : collect(from: anchors, requireBookId: false)
                if candidate.count > best.count {
                    best = candidate
                }
            }

            // 2. If bookNumericId is known, scan all links on the page matching that book's chapter URL pattern
            if let _ = bookNumericId {
                let allAnchors = (try? doc.select("a[href]").array()) ?? []
                let byBookId = collect(from: allAnchors, requireBookId: true)
                if byBookId.count > best.count {
                    best = byBookId
                }
            }

            // 3. Fallback: pick container with most chapter-like links even without bookNumericId
            if best.isEmpty {
                for sel in containerSelectors {
                    let anchors = (try? doc.select(sel).array()) ?? []
                    let candidate = collect(from: anchors, requireBookId: false)
                    if candidate.count > best.count {
                        best = candidate
                    }
                }
            }

            return best
        } catch {
            return []
        }
    }

    private static func firstRegexCapture(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(location: 0, length: (text as NSString).length)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2 else { return nil }
        let capture = match.range(at: 1)
        guard capture.location != NSNotFound else { return nil }
        return (text as NSString).substring(with: capture)
    }

    /// Applies enabled replace rules (filtered by optional scope) and normalizes paragraph spacing.
    static func clean(
        _ text: String,
        rules: [ReplaceRuleRecord],
        bookTitle: String? = nil,
        sourceUrl: String? = nil
    ) -> String {
        var current = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")

        for rule in rules where rule.enabled {
            guard ruleMatchesScope(rule.scope, bookTitle: bookTitle, sourceUrl: sourceUrl) else { continue }
            guard !rule.pattern.isEmpty else { continue }

            if rule.isRegex {
                if let regex = try? NSRegularExpression(pattern: rule.pattern, options: []) {
                    let fullRange = NSRange(location: 0, length: (current as NSString).length)
                    current = regex.stringByReplacingMatches(in: current, options: [], range: fullRange, withTemplate: rule.replacement)
                }
            } else {
                current = current.replacingOccurrences(of: rule.pattern, with: rule.replacement)
            }
        }

        return normalizeParagraphs(current)
    }

    static func normalizeParagraphs(_ text: String) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n\n")
    }

    private static func ruleMatchesScope(_ scope: String?, bookTitle: String?, sourceUrl: String?) -> Bool {
        guard let scope = scope?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty else {
            return true
        }
        let tokens = scope.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return true }
        for token in tokens {
            if let title = bookTitle, title.localizedCaseInsensitiveContains(token) { return true }
            if let url = sourceUrl, url.localizedCaseInsensitiveContains(token) { return true }
        }
        return false
    }
}
