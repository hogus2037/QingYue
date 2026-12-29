import Foundation

final class SourceContentService: @unchecked Sendable {
    private let httpExecutor: HTTPExecutor
    private let sourceRepo: SourceRepository
    private let bookRepo: BookRepository

    init(
        httpExecutor: HTTPExecutor = HTTPExecutor(),
        sourceRepo: SourceRepository,
        bookRepo: BookRepository
    ) {
        self.httpExecutor = httpExecutor
        self.sourceRepo = sourceRepo
        self.bookRepo = bookRepo
    }

    func search(keyword: String, sourceRecord: BookSourceRecord, forceWebView: Bool = false) async throws -> [SearchBookResult] {
        guard let legado = sourceRecord.decodedLegadoSource(),
              let searchUrl = legado.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !searchUrl.isEmpty,
              !searchUrl.hasPrefix("data:"),
              LegadoJSRuntime.detectUnsupportedJavaReflection(in: searchUrl) == nil,
              let ruleSearch = legado.ruleSearch else {
            return []
        }

        let spec = LegadoRequestSpec.parse(
            template: searchUrl,
            baseUrl: legado.bookSourceUrl,
            key: keyword,
            page: 1,
            defaultHeadersJson: legado.header,
            source: legado
        )
        let useWebView = forceWebView || sourceRecord.preferWebView || spec.webView

        let startedAt = Date()
        let html: String
        let finalURL: URL
        if useWebView {
            guard let url = URL(string: spec.url) else { throw FetchError.invalidURL(spec.url) }
            (html, finalURL) = try await WebSessionManager.shared.fetchHTML(url: url, timeoutSeconds: 12, highPriority: false)
        } else {
            do {
                (html, finalURL) = try await httpExecutor.fetch(spec, timeoutSeconds: 5.5, attachWebKitCookies: false)
            } catch FetchError.cloudflareChallenge(let challengeURL) {
                // If the user already cleared this site's challenge (cf_clearance present in the shared WebView store),
                // reuse that session once instead of prompting again.
                if await WebSessionManager.shared.hasClearanceCookie(for: challengeURL) {
                    (html, finalURL) = try await WebSessionManager.shared.fetchHTML(url: challengeURL, timeoutSeconds: 12, highPriority: false)
                } else {
                    throw FetchError.cloudflareChallenge(challengeURL)
                }
            }
        }
        let elapsedMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))
        #if DEBUG
        BatchTestDiagnostics.log("fetched \(sourceRecord.name) bytes=\(html.utf8.count) final=\(finalURL.absoluteString.prefix(80))")
        #endif
        let items = (try? LegadoRuleEngine.evalElements(rule: ruleSearch.bookList, content: html, baseUrl: finalURL.absoluteString, source: legado)) ?? []

        var results: [SearchBookResult] = []
        for itemHTML in items {
            let name = (try? LegadoRuleEngine.evalElementString(rule: ruleSearch.name, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
            let bookUrl = (try? LegadoRuleEngine.evalElementString(rule: ruleSearch.bookUrl, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
            guard !name.isEmpty, !bookUrl.isEmpty else { continue }

            let author = try? LegadoRuleEngine.evalElementString(rule: ruleSearch.author, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let coverUrl = try? LegadoRuleEngine.evalElementString(rule: ruleSearch.coverUrl, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let intro = try? LegadoRuleEngine.evalElementString(rule: ruleSearch.intro, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let lastChapter = try? LegadoRuleEngine.evalElementString(rule: ruleSearch.lastChapter, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)

            results.append(
                SearchBookResult(
                    sourceId: sourceRecord.id,
                    sourceName: sourceRecord.name,
                    title: name,
                    author: author?.isEmpty == true ? nil : author,
                    bookUrl: LegadoRequestSpec.resolveURL(bookUrl, baseUrl: finalURL.absoluteString),
                    coverUrl: coverUrl?.isEmpty == true ? nil : LegadoRequestSpec.resolveURL(coverUrl ?? "", baseUrl: finalURL.absoluteString),
                    intro: intro?.isEmpty == true ? nil : intro,
                    latestChapter: lastChapter?.isEmpty == true ? nil : lastChapter,
                    sourceWeight: sourceRecord.weight,
                    responseTimeMs: elapsedMs
                )
            )
        }

        // Handle direct redirect to a book detail page (common when search finds a single exact match on Chinese novel sites)
        if results.isEmpty,
           finalURL.absoluteString != spec.url,
           (finalURL.path.contains("/book/") || finalURL.path.contains("/novel/")) {
            let meta = TextCleaner.extractBookMetadata(fromHTML: html, baseUrl: finalURL.absoluteString)
            if let title = meta.title, !title.isEmpty {
                results.append(
                    SearchBookResult(
                        sourceId: sourceRecord.id,
                        sourceName: sourceRecord.name,
                        title: title,
                        author: meta.author,
                        bookUrl: finalURL.absoluteString,
                        coverUrl: meta.coverUrl,
                        intro: meta.intro,
                        latestChapter: nil,
                        sourceWeight: sourceRecord.weight,
                        responseTimeMs: elapsedMs
                    )
                )
            }
        }

        return results
    }

    /// Fetches a single page of discovery results from a Legado `exploreUrl` category template
    /// using `ruleExplore` (with automatic `ruleSearch` fallback via `effectiveExploreRule`).
    func fetchExplore(
        urlTemplate: String,
        page: Int = 1,
        sourceRecord: BookSourceRecord,
        forceWebView: Bool = false
    ) async throws -> [SearchBookResult] {
        guard let legado = sourceRecord.decodedLegadoSource(),
              let ruleExplore = legado.effectiveExploreRule else {
            return []
        }

        let trimmedTemplate = urlTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTemplate.isEmpty else { return [] }

        let spec = LegadoRequestSpec.parse(
            template: trimmedTemplate,
            baseUrl: legado.bookSourceUrl,
            key: nil,
            page: page,
            defaultHeadersJson: legado.header,
            source: legado
        )

        let startedAt = Date()
        let preferWebView = forceWebView || sourceRecord.preferWebView || spec.webView
        let (html, finalURL) = try await load(spec: spec, preferWebView: preferWebView, highPriority: true)
        let elapsedMs = max(1, Int(Date().timeIntervalSince(startedAt) * 1000))

        let items = (try? LegadoRuleEngine.evalElements(
            rule: ruleExplore.bookList,
            content: html,
            baseUrl: finalURL.absoluteString,
            source: legado
        )) ?? []

        var results: [SearchBookResult] = []
        results.reserveCapacity(items.count)
        for itemHTML in items {
            let name = (try? LegadoRuleEngine.evalElementString(rule: ruleExplore.name, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
            let bookUrl = (try? LegadoRuleEngine.evalElementString(rule: ruleExplore.bookUrl, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
            guard !name.isEmpty, !bookUrl.isEmpty else { continue }

            let author = try? LegadoRuleEngine.evalElementString(rule: ruleExplore.author, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let coverUrl = try? LegadoRuleEngine.evalElementString(rule: ruleExplore.coverUrl, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let intro = try? LegadoRuleEngine.evalElementString(rule: ruleExplore.intro, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)
            let lastChapter = try? LegadoRuleEngine.evalElementString(rule: ruleExplore.lastChapter, htmlSnippet: itemHTML, baseUrl: finalURL.absoluteString, source: legado)

            results.append(
                SearchBookResult(
                    sourceId: sourceRecord.id,
                    sourceName: sourceRecord.name,
                    title: name,
                    author: author?.isEmpty == true ? nil : author,
                    bookUrl: LegadoRequestSpec.resolveURL(bookUrl, baseUrl: finalURL.absoluteString),
                    coverUrl: coverUrl?.isEmpty == true ? nil : LegadoRequestSpec.resolveURL(coverUrl ?? "", baseUrl: finalURL.absoluteString),
                    intro: intro?.isEmpty == true ? nil : intro,
                    latestChapter: lastChapter?.isEmpty == true ? nil : lastChapter,
                    sourceWeight: sourceRecord.weight,
                    responseTimeMs: elapsedMs
                )
            )
        }
        return results
    }

    func fetchToc(bookUrl: String, tocUrl: String?, sourceRecord: BookSourceRecord?) async throws -> [TocChapterItem] {
        let result = try await fetchBookInfoAndToc(
            bookUrl: bookUrl,
            tocUrl: tocUrl,
            sampleChapterUrl: nil,
            sourceRecord: sourceRecord,
            includeToc: true
        )
        return result.chapters
    }

    /// Fetches book metadata (cover, author, title, intro) and optionally the full chapter list.
    func fetchBookInfoAndToc(
        bookUrl: String,
        tocUrl: String?,
        sampleChapterUrl: String?,
        sourceRecord: BookSourceRecord?,
        includeToc: Bool,
        forceWebView: Bool = false
    ) async throws -> (metadata: ExtractedBookMetadata, chapters: [TocChapterItem]) {
        let legado = sourceRecord?.decodedLegadoSource()
        let baseUrl = sourceRecord?.sourceUrl ?? bookUrl
        let preferWebView = forceWebView || (sourceRecord?.preferWebView ?? true)

        let candidates = deriveCandidateURLs(bookUrl: bookUrl, tocUrl: tocUrl, sampleChapterUrl: sampleChapterUrl)
        var metadata = ExtractedBookMetadata()
        var chapters: [TocChapterItem] = []

        // 1. Fetch book info page first to collect cover, author, title, intro (and possibly chapters + full TOC link)
        var explicitRuleTocUrl: String?
        if let infoURL = candidates.infoUrl {
            let spec = LegadoRequestSpec.parse(template: infoURL, baseUrl: baseUrl, defaultHeadersJson: legado?.header, source: legado)
            do {
                let (html, finalURL) = try await load(spec: spec, preferWebView: preferWebView || spec.webView, highPriority: false)
                var infoScopePayload = html
                if let initRule = legado?.ruleBookInfo?.initRule, !initRule.isEmpty,
                   let narrowed = try? LegadoRuleEngine.evalString(rule: initRule, content: html, baseUrl: finalURL.absoluteString, source: legado),
                   !narrowed.isEmpty {
                    infoScopePayload = narrowed
                }

                // Prefer explicit Legado `ruleBookInfo` first, then fall back to generic HTML metadata extraction
                if let infoRule = legado?.ruleBookInfo {
                    if let r = infoRule.name, let v = try? LegadoRuleEngine.evalString(rule: r, content: infoScopePayload, baseUrl: finalURL.absoluteString, source: legado), !v.isEmpty {
                        metadata.title = v
                    }
                    if let r = infoRule.author, let v = try? LegadoRuleEngine.evalString(rule: r, content: infoScopePayload, baseUrl: finalURL.absoluteString, source: legado), !v.isEmpty {
                        metadata.author = v
                    }
                    if let r = infoRule.coverUrl, let v = try? LegadoRuleEngine.evalString(rule: r, content: infoScopePayload, baseUrl: finalURL.absoluteString, source: legado), !v.isEmpty {
                        metadata.coverUrl = LegadoRequestSpec.resolveURL(v, baseUrl: finalURL.absoluteString)
                    }
                    if let r = infoRule.intro, let v = try? LegadoRuleEngine.evalString(rule: r, content: infoScopePayload, baseUrl: finalURL.absoluteString, source: legado), !v.isEmpty {
                        metadata.intro = v.contains("<") ? TextCleaner.extractParagraphsFromHTML(v) : v
                    }
                    if let r = infoRule.tocUrl, let v = try? LegadoRuleEngine.evalString(rule: r, content: infoScopePayload, baseUrl: finalURL.absoluteString, source: legado), !v.isEmpty {
                        let resolved = LegadoRequestSpec.resolveURL(v, baseUrl: finalURL.absoluteString)
                        metadata.tocUrl = resolved
                        explicitRuleTocUrl = resolved
                    }
                }

                let genericMeta = TextCleaner.extractBookMetadata(fromHTML: html, baseUrl: finalURL.absoluteString)
                if metadata.title == nil { metadata.title = genericMeta.title }
                if metadata.author == nil { metadata.author = genericMeta.author }
                if metadata.coverUrl == nil { metadata.coverUrl = genericMeta.coverUrl }
                if metadata.intro == nil { metadata.intro = genericMeta.intro }
                if metadata.tocUrl == nil { metadata.tocUrl = genericMeta.tocUrl }

                if includeToc {
                    chapters = extractTocItems(html: html, finalURL: finalURL, legado: legado)
                }
            } catch FetchError.cloudflareChallenge(let challengeURL) {
                throw FetchError.cloudflareChallenge(challengeURL)
            } catch {
                // Non-CF info fetch failure: continue to TOC candidates
            }
        }

        // 2. If full TOC is requested and we have a dedicated TOC URL (or the detail page had few chapters), fetch TOC page
        if includeToc && (metadata.tocUrl != nil || chapters.count < 20) {
            var tocCandidates: [String] = []
            // Prefer the freshly evaluated `ruleBookInfo.tocUrl` / discovered TOC URL ahead of any stale cached `book.tocUrl`
            if let discovered = metadata.tocUrl, !discovered.isEmpty {
                tocCandidates.append(discovered)
            }
            for u in candidates.tocUrls where !tocCandidates.contains(u) {
                tocCandidates.append(u)
            }

            var tried = Set<String>()
            if let infoURL = candidates.infoUrl { tried.insert(infoURL) }

            for urlStr in tocCandidates {
                guard !tried.contains(urlStr) else { continue }
                tried.insert(urlStr)

                let spec = LegadoRequestSpec.parse(template: urlStr, baseUrl: baseUrl, defaultHeadersJson: legado?.header, source: legado)
                let html: String
                let finalURL: URL
                do {
                    (html, finalURL) = try await load(spec: spec, preferWebView: preferWebView || spec.webView, highPriority: true)
                } catch FetchError.cloudflareChallenge(let challengeURL) {
                    throw FetchError.cloudflareChallenge(challengeURL)
                } catch {
                    continue
                }

                let tocMeta = TextCleaner.extractBookMetadata(fromHTML: html, baseUrl: finalURL.absoluteString)
                if metadata.title == nil { metadata.title = tocMeta.title }
                if metadata.author == nil { metadata.author = tocMeta.author }
                if metadata.coverUrl == nil { metadata.coverUrl = tocMeta.coverUrl }
                if metadata.intro == nil { metadata.intro = tocMeta.intro }

                var extracted = extractTocItems(html: html, finalURL: finalURL, legado: legado)

                // Follow `ruleToc.nextTocUrl` pagination if the source splits TOC across multiple pages (cap at 10 pages)
                if let nextRule = legado?.ruleToc?.nextTocUrl, !nextRule.isEmpty, !extracted.isEmpty {
                    var seenUrls = Set(extracted.map(\.url))
                    var currentHTML = html
                    var currentFinal = finalURL
                    var visitedPages: Set<String> = [finalURL.absoluteString]

                    for _ in 0..<10 {
                        guard let nextHref = try? LegadoRuleEngine.evalString(rule: nextRule, content: currentHTML, baseUrl: currentFinal.absoluteString, source: legado),
                              !nextHref.isEmpty else { break }
                        let resolvedNext = LegadoRequestSpec.resolveURL(nextHref, baseUrl: currentFinal.absoluteString)
                        guard !visitedPages.contains(resolvedNext) else { break }
                        visitedPages.insert(resolvedNext)

                        let nextSpec = LegadoRequestSpec.parse(template: resolvedNext, baseUrl: baseUrl, defaultHeadersJson: legado?.header, source: legado)
                        guard let (nextHTML, nextFinal) = try? await load(spec: nextSpec, preferWebView: preferWebView || nextSpec.webView, highPriority: false) else {
                            break
                        }
                        let more = extractTocItems(html: nextHTML, finalURL: nextFinal, legado: legado)
                        var added = 0
                        for item in more where !seenUrls.contains(item.url) {
                            seenUrls.insert(item.url)
                            extracted.append(item)
                            added += 1
                        }
                        if added == 0 { break }
                        currentHTML = nextHTML
                        currentFinal = nextFinal
                    }
                }

                let isExplicitRuleToc = (explicitRuleTocUrl != nil && urlStr == explicitRuleTocUrl)
                if !extracted.isEmpty && (extracted.count > chapters.count || (isExplicitRuleToc && extracted.count >= chapters.count)) {
                    chapters = extracted
                    metadata.tocUrl = finalURL.absoluteString
                }
                if chapters.count >= 25 || (isExplicitRuleToc && !extracted.isEmpty) {
                    break
                }
            }
        }

        return (metadata, chapters)
    }

    private func extractTocItems(html: String, finalURL: URL, legado: LegadoBookSource?) -> [TocChapterItem] {
        // Generic DOM enhancement: if a chapter list uses explicit `li[data-num]` ordering attributes, sort ascending by `data-num`.
        if html.contains("data-num=") {
            let sortedByDataNum = TextCleaner.extractFullToc(fromHTML: html, baseUrl: finalURL.absoluteString)
            if sortedByDataNum.count >= 2 {
                return sortedByDataNum
            }
        }

        var ruleItems: [TocChapterItem] = []
        if let ruleToc = legado?.ruleToc,
           let listRule = ruleToc.chapterList, !listRule.isEmpty,
           let elements = try? LegadoRuleEngine.evalElements(rule: listRule, content: html, baseUrl: finalURL.absoluteString, source: legado) {
            var seen = Set<String>()
            for el in elements {
                let title = (try? LegadoRuleEngine.evalElementString(rule: ruleToc.chapterName ?? "text", htmlSnippet: el, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
                let url = (try? LegadoRuleEngine.evalElementString(rule: ruleToc.chapterUrl ?? "href", htmlSnippet: el, baseUrl: finalURL.absoluteString, source: legado)) ?? ""
                guard !title.isEmpty, !url.isEmpty else { continue }
                let resolved = LegadoRequestSpec.resolveURL(url, baseUrl: finalURL.absoluteString)
                guard !seen.contains(resolved) else { continue }
                seen.insert(resolved)
                ruleItems.append(TocChapterItem(title: title, url: resolved))
            }
        }

        // Strictly trust explicit Legado `ruleToc` results whenever present (prevents nav/sidebar links from hijacking real TOC).
        if !ruleItems.isEmpty {
            return ruleItems
        }
        return TextCleaner.extractFullToc(fromHTML: html, baseUrl: finalURL.absoluteString)
    }

    private func deriveCandidateURLs(bookUrl: String, tocUrl: String?, sampleChapterUrl: String?) -> (infoUrl: String?, tocUrls: [String]) {
        var tocUrls: [String] = []
        if let tocUrl, !tocUrl.isEmpty {
            tocUrls.append(tocUrl)
        }

        let infoUrl = bookUrl.hasPrefix("http") ? bookUrl : tocUrl
        if let infoUrl, !tocUrls.contains(infoUrl) {
            tocUrls.append(infoUrl)
        }
        return (infoUrl, tocUrls)
    }

    func fetchChapterContent(
        chapterUrl: String,
        bookTitle: String?,
        sourceRecord: BookSourceRecord?,
        highPriority: Bool = false
    ) async throws -> ExtractedChapter {
        let baseUrl = sourceRecord?.sourceUrl ?? chapterUrl
        let preferWebView = sourceRecord?.preferWebView ?? true
        let legado = sourceRecord?.decodedLegadoSource()
        let spec = LegadoRequestSpec.parse(template: chapterUrl, baseUrl: baseUrl, defaultHeadersJson: legado?.header, source: legado)

        let (html, finalURL) = try await load(spec: spec, preferWebView: preferWebView || spec.webView, highPriority: highPriority)

        var title = ""
        var rawContent = ""
        var prevUrl: String?
        var nextUrl: String?
        var tocUrl: String?

        if let ruleContent = legado?.ruleContent {
            let bookMeta = LegadoBookMeta(name: bookTitle ?? "", origin: baseUrl)
            if let titleRule = ruleContent.title, !titleRule.isEmpty {
                title = (try? LegadoRuleEngine.evalString(rule: titleRule, content: html, baseUrl: finalURL.absoluteString, source: legado, book: bookMeta)) ?? ""
            }
            let vars = title.isEmpty ? [:] : ["title": title]
            if let contentRule = ruleContent.content, !contentRule.isEmpty {
                rawContent = (try? LegadoRuleEngine.evalString(rule: contentRule, content: html, baseUrl: finalURL.absoluteString, variables: vars, source: legado, book: bookMeta)) ?? ""
            }
            if let prevRule = ruleContent.prevContentUrl, !prevRule.isEmpty {
                let p = (try? LegadoRuleEngine.evalString(rule: prevRule, content: html, baseUrl: finalURL.absoluteString, source: legado, book: bookMeta)) ?? ""
                if !p.isEmpty, p != finalURL.absoluteString {
                    prevUrl = LegadoRequestSpec.resolveURL(p, baseUrl: finalURL.absoluteString)
                }
            }
            if let nextRule = ruleContent.nextContentUrl, !nextRule.isEmpty {
                let n = (try? LegadoRuleEngine.evalString(rule: nextRule, content: html, baseUrl: finalURL.absoluteString, source: legado, book: bookMeta)) ?? ""
                if !n.isEmpty, n != finalURL.absoluteString {
                    nextUrl = LegadoRequestSpec.resolveURL(n, baseUrl: finalURL.absoluteString)
                }
            }

            // If `ruleContent.nextContentUrl` is defined for multi-page chapter continuation (e.g. `123_2.html` / `下一页`),
            // stitch up to 5 continuation pages together automatically.
            if let nextRule = ruleContent.nextContentUrl, !nextRule.isEmpty,
               let contentRule = ruleContent.content, !contentRule.isEmpty,
               !rawContent.isEmpty {
                var visited: Set<String> = [finalURL.absoluteString]
                var candidateNext = nextUrl
                var stitched = rawContent
                for _ in 0..<5 {
                    guard let nextPageUrl = candidateNext,
                          !visited.contains(nextPageUrl),
                          Self.looksLikeSameChapterContinuation(currentURL: finalURL.absoluteString, nextURL: nextPageUrl) else {
                        break
                    }
                    visited.insert(nextPageUrl)
                    let nextSpec = LegadoRequestSpec.parse(template: nextPageUrl, baseUrl: baseUrl, defaultHeadersJson: legado?.header)
                    guard let (nextHTML, nextFinal) = try? await load(spec: nextSpec, preferWebView: preferWebView || nextSpec.webView, highPriority: highPriority) else {
                        break
                    }
                    let extra = (try? LegadoRuleEngine.evalString(rule: contentRule, content: nextHTML, baseUrl: nextFinal.absoluteString, variables: vars)) ?? ""
                    if !extra.isEmpty {
                        stitched += "\n" + extra
                    }
                    let follow = (try? LegadoRuleEngine.evalString(rule: nextRule, content: nextHTML, baseUrl: nextFinal.absoluteString)) ?? ""
                    candidateNext = follow.isEmpty ? nil : LegadoRequestSpec.resolveURL(follow, baseUrl: nextFinal.absoluteString)
                }
                rawContent = stitched
            }
        }

        // Convert matched content HTML/text into clean paragraphs
        var body: String
        if !rawContent.isEmpty {
            body = rawContent.contains("<") ? TextCleaner.extractParagraphsFromHTML(rawContent) : TextCleaner.normalizeParagraphs(rawContent)
        } else {
            body = ""
        }

        // Apply source-specific `ruleContent.replaceRegex` (ads/watermarks defined by the Legado source itself)
        if !body.isEmpty, let sourceReplace = legado?.ruleContent?.replaceRegex, !sourceReplace.isEmpty {
            body = LegadoRuleEngine.applyContentReplaceRegex(sourceReplace, to: body, baseUrl: finalURL.absoluteString, source: legado)
        }

        // Only fall back to generic HTML extraction if the source had no content rule or produced empty content
        if body.isEmpty {
            body = TextCleaner.extractMainBodyFromHTML(html)
        }

        if title.isEmpty {
            title = TextCleaner.extractTitleFromHTML(html)
        }
        let navFallback = TextCleaner.extractNavigationLinks(fromHTML: html, baseUrl: finalURL.absoluteString)
        if prevUrl == nil { prevUrl = navFallback.prevUrl }
        if nextUrl == nil { nextUrl = navFallback.nextUrl }
        tocUrl = navFallback.tocUrl

        let replaceRules = (try? sourceRepo.fetchReplaceRules(enabledOnly: true)) ?? []
        body = TextCleaner.clean(body, rules: replaceRules, bookTitle: bookTitle, sourceUrl: sourceRecord?.sourceUrl)

        guard !body.isEmpty else {
            throw FetchError.emptyContent
        }

        return ExtractedChapter(
            title: title,
            body: body,
            prevUrl: prevUrl,
            nextUrl: nextUrl,
            tocUrl: tocUrl,
            bookTitle: bookTitle
        )
    }

    private static func looksLikeSameChapterContinuation(currentURL: String, nextURL: String) -> Bool {
        // Common same-chapter pagination patterns: `chapter_2.html`, `12345-2.html`, `?page=2`, `/2.html`
        let lowerNext = nextURL.lowercased()
        if lowerNext.contains("page=") || lowerNext.contains("p=") {
            return true
        }
        if let curNoExt = currentURL.components(separatedBy: ".").first,
           lowerNext.hasPrefix(curNoExt.lowercased() + "_") || lowerNext.hasPrefix(curNoExt.lowercased() + "-") {
            return true
        }
        return false
    }

    private func load(spec: LegadoRequestSpec, preferWebView: Bool, highPriority: Bool = false) async throws -> (html: String, finalURL: URL) {
        if preferWebView {
            guard let url = URL(string: spec.url) else { throw FetchError.invalidURL(spec.url) }
            return try await WebSessionManager.shared.fetchHTML(url: url, highPriority: highPriority)
        }
        do {
            return try await httpExecutor.fetch(spec)
        } catch FetchError.cloudflareChallenge(let challengeURL) {
            // Reuse the shared WebView session if the user has already cleared this site's challenge.
            if await WebSessionManager.shared.hasClearanceCookie(for: challengeURL) {
                return try await WebSessionManager.shared.fetchHTML(url: challengeURL, highPriority: highPriority)
            }
            throw FetchError.cloudflareChallenge(challengeURL)
        }
    }
}
