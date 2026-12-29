import Foundation
import CoreGraphics
import Observation

@MainActor
@Observable
final class ReaderViewModel {
    var book: BookRecord
    private let bookRepo: BookRepository
    private let sourceRepo: SourceRepository
    private let contentService: SourceContentService
    private let preloadScheduler: PreloadScheduler

    var sourceRecord: BookSourceRecord?
    var chapters: [ChapterRecord] = []
    var currentChapter: ChapterRecord?
    var currentBodyText: String = ""
    var layout: ChapterLayout?
    var previousLayout: ChapterLayout?
    var nextLayout: ChapterLayout?
    var isLoadingToc = false
    private var hasAttemptedAutoToc = false
    private var pendingTocRefreshAfterChallenge = false
    var currentPageIndex: Int = 0 {
        didSet {
            guard currentPageIndex != oldValue else { return }
            persistProgress()
            triggerPreloadIfNeeded()
        }
    }

    // In-memory LRU layout & body caches for instant zero-flash backward/forward page turns
    private var layoutCache: [String: ChapterLayout] = [:]
    private var bodyCache: [String: String] = [:]
    private var cacheOrder: [String] = []
    private let maxCachedChapters = 8

    var config: TypographyConfig = TypographyConfig.load()
    var viewportSize: CGSize = .zero
    var safeTop: CGFloat = 0
    var safeBottom: CGFloat = 0
    var isLoading = false
    var errorMessage: String?
    var toastMessage: String?
    var challengeURL: URL?
    var pageResetToken = UUID()

    // Auto page-turn timer state
    var isAutoPaging = false
    private var autoPageTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    private enum ChallengeOrigin {
        case none
        case tocRefresh
        case backgroundPreload
        case chapterLoad(chapter: ChapterRecord, targetCharOffset: Int, jumpToLastPage: Bool)
    }

    private var pendingJumpToLastPage = false
    private var pendingTargetCharOffset: Int?
    private var pendingFailedChapter: ChapterRecord?
    private var challengeOrigin: ChallengeOrigin = .none
    var suppressTapUntil: Date = .distantPast

    /// True when the book already has a multi-chapter TOC (in which case we strictly respect TOC boundaries
    /// instead of blindly following page-scraped `nextUrl` / `prevUrl` links that point to book info or end pages).
    private var hasFullToc: Bool {
        chapters.count > 1
    }

    private func validFallbackNavigationURL(_ raw: String?) -> String? {
        guard !hasFullToc,
              let url = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !url.isEmpty else {
            return nil
        }
        guard !TextCleaner.isLikelyNonChapterURL(
            url,
            currentChapterUrl: currentChapter?.url,
            tocUrl: book.tocUrl,
            bookUrl: book.bookUrl,
            sourceUrl: sourceRecord?.sourceUrl
        ) else {
            return nil
        }
        return url
    }

    var hasNextChapter: Bool {
        guard let currentChapter else { return false }
        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }) {
            if idx + 1 < chapters.count {
                return true
            }
            // At the final chapter of a loaded TOC: stop here instead of following non-content links
            if hasFullToc {
                return false
            }
        }
        return validFallbackNavigationURL(currentChapter.nextUrl) != nil
    }

    var hasPreviousChapter: Bool {
        guard let currentChapter else { return false }
        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }) {
            if idx > 0 {
                return true
            }
            if hasFullToc {
                return false
            }
        }
        return validFallbackNavigationURL(currentChapter.prevUrl) != nil
    }

    init(
        book: BookRecord,
        bookRepo: BookRepository,
        sourceRepo: SourceRepository,
        contentService: SourceContentService,
        preloadScheduler: PreloadScheduler
    ) {
        self.book = book
        self.bookRepo = bookRepo
        self.sourceRepo = sourceRepo
        self.contentService = contentService
        self.preloadScheduler = preloadScheduler
    }

    func start(initialChapterId: String?) async {
        sourceRecord = try? sourceRepo.fetchSource(id: book.sourceId)
        chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? []

        // If no chapters cached yet and we have a source with TOC rule, try fetching TOC
        if chapters.isEmpty, let sourceRecord {
            isLoading = true
            do {
                let toc = try await contentService.fetchToc(bookUrl: book.bookUrl, tocUrl: book.tocUrl, sourceRecord: sourceRecord)
                if !toc.isEmpty {
                    chapters = try bookRepo.upsertChapters(
                        bookId: book.id,
                        tocItems: toc.map { ($0.title, $0.url) }
                    )
                }
            } catch FetchError.cloudflareChallenge(let url) {
                challengeURL = url
                isLoading = false
                return
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }

        let savedProgress = try? bookRepo.fetchProgress(bookId: book.id)
        let targetChapter: ChapterRecord?
        if let initialChapterId, let found = chapters.first(where: { $0.id == initialChapterId }) {
            targetChapter = found
            pendingTargetCharOffset = 0
        } else if let savedProgress, let found = chapters.first(where: { $0.id == savedProgress.chapterId || $0.url == savedProgress.chapterUrl }) {
            targetChapter = found
            pendingTargetCharOffset = savedProgress.charOffset
        } else if let savedProgress, !savedProgress.chapterTitle.isEmpty,
                  let matchedByTitle = Self.findBestMatchingChapter(in: chapters, oldTitle: savedProgress.chapterTitle, oldOrderIndex: 0) {
            targetChapter = matchedByTitle
            pendingTargetCharOffset = 0
        } else {
            targetChapter = chapters.first
            pendingTargetCharOffset = 0
        }

        if let targetChapter {
            await loadChapter(targetChapter, targetCharOffset: pendingTargetCharOffset ?? 0, jumpToLastPage: false)
            // If book was opened from a single browser chapter or is missing cover/author, fetch full TOC & metadata in background
            if book.sourceId != "builtin" && book.sourceId != "local",
               (chapters.count <= 5 || (book.coverUrl ?? "").isEmpty || (book.author ?? "").isEmpty) {
                Task { [weak self] in
                    await self?.refreshFullTocAndMetadata(silent: true)
                }
            }
        } else {
            errorMessage = "当前书籍暂无章节，请从浏览器进入正文页或刷新目录。"
        }
    }

    /// Fetches full book catalog and updates cover/author/intro metadata without disrupting current reading position.
    func refreshFullTocAndMetadata(silent: Bool = false) async {
        guard book.sourceId != "builtin" && book.sourceId != "local" else { return }
        guard !isLoadingToc else { return }
        isLoadingToc = true
        hasAttemptedAutoToc = true
        defer { isLoadingToc = false }

        do {
            let sampleUrl = currentChapter?.url ?? chapters.first?.url
            let result = try await contentService.fetchBookInfoAndToc(
                bookUrl: book.bookUrl,
                tocUrl: book.tocUrl,
                sampleChapterUrl: sampleUrl,
                sourceRecord: sourceRecord,
                includeToc: true
            )

            // Update book metadata (cover, author, title, intro, tocUrl)
            var updatedBook = (try? bookRepo.fetchBook(id: book.id)) ?? book
            var bookChanged = false
            if let metaTitle = result.metadata.title, !metaTitle.isEmpty,
               (updatedBook.title.isEmpty || updatedBook.title == "网页小说") {
                updatedBook.title = metaTitle
                bookChanged = true
            }
            if let author = result.metadata.author, !author.isEmpty, updatedBook.author != author {
                updatedBook.author = author
                bookChanged = true
            }
            if let cover = result.metadata.coverUrl, !cover.isEmpty, updatedBook.coverUrl != cover {
                updatedBook.coverUrl = cover
                bookChanged = true
            }
            if let intro = result.metadata.intro, !intro.isEmpty, (updatedBook.intro ?? "").isEmpty {
                updatedBook.intro = intro
                bookChanged = true
            }
            if let toc = result.metadata.tocUrl, !toc.isEmpty, updatedBook.tocUrl != toc {
                updatedBook.tocUrl = toc
                bookChanged = true
            }
            if bookChanged {
                updatedBook.updatedAt = Date().timeIntervalSince1970
                try? bookRepo.saveBook(updatedBook)
                self.book = updatedBook
                if let cover = updatedBook.coverUrl {
                    Task.detached { _ = await CoverImageCache.shared.loadImage(urlString: cover, referer: updatedBook.bookUrl) }
                }
            }

            if !result.chapters.isEmpty {
                let merged = try bookRepo.upsertChapters(
                    bookId: book.id,
                    tocItems: result.chapters.map { ($0.title, $0.url) }
                )
                self.chapters = merged
                if let cur = currentChapter,
                   let refreshedCur = merged.first(where: { $0.id == cur.id || $0.url == cur.url }) {
                    self.currentChapter = refreshedCur
                }
                warmAdjacentLayouts()
                if !silent {
                    showToast("已更新完整目录（共 \(merged.count) 章）")
                }
            } else if !silent {
                showToast("未在原站检测到更多章节")
            }
        } catch FetchError.cloudflareChallenge(let url) {
            if !silent {
                pendingTocRefreshAfterChallenge = true
                challengeOrigin = .tocRefresh
                challengeURL = url
            }
        } catch {
            if !silent {
                showToast("目录刷新失败：\(error.localizedDescription)")
            }
        }
    }

    func ensureTocLoadedWhenOpeningSheet() {
        guard book.sourceId != "builtin" && book.sourceId != "local" else { return }
        if chapters.count <= 5 && !isLoadingToc && !hasAttemptedAutoToc {
            Task { await refreshFullTocAndMetadata(silent: false) }
        }
    }

    /// Removes user-selected chapters from this book's TOC, re-links neighbors, and switches smoothly if the current chapter was deleted.
    func deleteChapters(ids: [String]) async {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let oldIndex = currentChapter.flatMap { cur in chapters.firstIndex(where: { $0.id == cur.id }) } ?? 0
        let deletedCurrent = currentChapter.map { idSet.contains($0.id) } ?? false

        do {
            let remaining = try bookRepo.deleteChapters(bookId: book.id, chapterIds: ids)
            for id in idSet {
                layoutCache.removeValue(forKey: id)
                bodyCache.removeValue(forKey: id)
                cacheOrder.removeAll(where: { $0 == id })
            }

            chapters = remaining
            if let refreshedBook = try? bookRepo.fetchBook(id: book.id) {
                book = refreshedBook
            }

            if deletedCurrent {
                if remaining.isEmpty {
                    currentChapter = nil
                    currentBodyText = ""
                    layout = nil
                    previousLayout = nil
                    nextLayout = nil
                    errorMessage = "目录已清空，可点右上角刷新重新拉取目录。"
                } else {
                    let targetIndex = min(oldIndex, remaining.count - 1)
                    await loadChapter(remaining[targetIndex], targetCharOffset: 0, jumpToLastPage: false)
                }
            } else {
                if let cur = currentChapter,
                   let refreshedCur = remaining.first(where: { $0.id == cur.id }) {
                    currentChapter = refreshedCur
                }
                warmAdjacentLayouts()
            }

            showToast(ids.count == 1 ? "已删除该章节" : "已删除 \(ids.count) 个目录章节")
        } catch {
            showToast("删除章节失败：\(error.localizedDescription)")
        }
    }

    /// Switches the current book to another Legado source while preserving reading progress by chapter title / number matching.
    func switchSource(to variant: SearchBookResult) async -> Bool {
        guard !isLoading else { return false }
        let oldBook = book
        let oldSourceRecord = sourceRecord
        let oldChapterTitle = currentChapter?.title ?? ""
        let oldOrderIndex = chapters.firstIndex(where: { $0.id == currentChapter?.id }) ?? 0

        isLoading = true
        errorMessage = nil
        pauseAutoPaging()
        await preloadScheduler.cancelAll()

        do {
            guard let newSource = try sourceRepo.fetchSource(id: variant.sourceId) else {
                isLoading = false
                showToast("目标书源不存在或已被删除")
                return false
            }

            let fetched = try await contentService.fetchBookInfoAndToc(
                bookUrl: variant.bookUrl,
                tocUrl: nil,
                sampleChapterUrl: nil,
                sourceRecord: newSource,
                includeToc: true
            )

            guard !fetched.chapters.isEmpty else {
                isLoading = false
                showToast("「\(variant.sourceName)」暂未拉取到有效目录，已保留原书源")
                return false
            }

            // Commit book source switch in DB
            var updatedBook = (try? bookRepo.fetchBook(id: book.id)) ?? book
            updatedBook.sourceId = newSource.id
            updatedBook.bookUrl = variant.bookUrl
            updatedBook.tocUrl = fetched.metadata.tocUrl
            if (updatedBook.author ?? "").isEmpty, let a = variant.author ?? fetched.metadata.author, !a.isEmpty {
                updatedBook.author = a
            }
            if (updatedBook.coverUrl ?? "").isEmpty, let c = variant.coverUrl ?? fetched.metadata.coverUrl, !c.isEmpty {
                updatedBook.coverUrl = c
            }
            if (updatedBook.intro ?? "").isEmpty, let i = variant.intro ?? fetched.metadata.intro, !i.isEmpty {
                updatedBook.intro = i
            }
            updatedBook.updatedAt = Date().timeIntervalSince1970
            try bookRepo.saveBook(updatedBook)

            // Replace old source chapters cleanly with the new source's TOC
            let mergedChapters = try bookRepo.upsertChapters(
                bookId: updatedBook.id,
                tocItems: fetched.chapters.map { ($0.title, $0.url) }
            )

            self.book = updatedBook
            self.sourceRecord = newSource
            self.chapters = mergedChapters
            self.hasAttemptedAutoToc = true
            invalidateLayoutCache()
            bodyCache.removeAll()

            let matched = Self.findBestMatchingChapter(
                in: mergedChapters,
                oldTitle: oldChapterTitle,
                oldOrderIndex: oldOrderIndex
            ) ?? mergedChapters.first

            if let matched {
                await loadChapter(matched, targetCharOffset: 0, jumpToLastPage: false, forceRefetch: false)
                showToast("已切换到「\(variant.sourceName)」（共 \(mergedChapters.count) 章）")
                return true
            } else {
                isLoading = false
                return false
            }
        } catch FetchError.cloudflareChallenge(let url) {
            self.book = oldBook
            self.sourceRecord = oldSourceRecord
            isLoading = false
            challengeURL = url
            return false
        } catch {
            self.book = oldBook
            self.sourceRecord = oldSourceRecord
            isLoading = false
            showToast("换源失败：\(error.localizedDescription)")
            return false
        }
    }

    private static func findBestMatchingChapter(
        in chapters: [ChapterRecord],
        oldTitle: String,
        oldOrderIndex: Int
    ) -> ChapterRecord? {
        guard !chapters.isEmpty else { return nil }
        let normOld = normalizeChapterTitle(oldTitle)
        if !normOld.isEmpty {
            // 1. Exact normalized title match
            if let exact = chapters.first(where: { normalizeChapterTitle($0.title) == normOld }) {
                return exact
            }
            // 2. Match chapter number (e.g. 第352章 / 352)
            if let oldNum = extractChapterNumber(from: normOld) {
                if let byNum = chapters.first(where: { extractChapterNumber(from: normalizeChapterTitle($0.title)) == oldNum }) {
                    return byNum
                }
            }
            // 3. Substring containment on meaningful title suffix
            if normOld.count >= 4,
               let partial = chapters.first(where: {
                   let cand = normalizeChapterTitle($0.title)
                   return cand.contains(normOld) || normOld.contains(cand)
               }) {
                return partial
            }
        }
        // 4. Fallback to same chapter index clamped to new catalog range
        let clamped = min(max(0, oldOrderIndex), chapters.count - 1)
        return chapters[clamped]
    }

    private static func normalizeChapterTitle(_ raw: String) -> String {
        TextCleaner.convertTraditionalToSimplified(raw)
            .lowercased()
            .replacingOccurrences(of: #"[\s:：\-—_.,，。!?！？()（）【】\[\]《》]+"#, with: "", options: .regularExpression)
    }

    private static func extractChapterNumber(from normalizedTitle: String) -> Int? {
        if let regex = try? NSRegularExpression(pattern: #"第?(\d+)(?:章|节|回|话)?"#),
           let match = regex.firstMatch(in: normalizedTitle, range: NSRange(location: 0, length: (normalizedTitle as NSString).length)),
           match.numberOfRanges >= 2 {
            let numStr = (normalizedTitle as NSString).substring(with: match.range(at: 1))
            return Int(numStr)
        }
        return nil
    }

    func updateViewportSize(_ newSize: CGSize, safeTop: CGFloat = 0, safeBottom: CGFloat = 0) {
        guard newSize.width > 50, newSize.height > 50 else { return }
        let sizeChanged = abs(newSize.width - viewportSize.width) > 1 || abs(newSize.height - viewportSize.height) > 1
        let insetsChanged = abs(safeTop - self.safeTop) > 1 || abs(safeBottom - self.safeBottom) > 1
        guard sizeChanged || insetsChanged || layout == nil else { return }
        let anchor = layout?.charOffset(forPageIndex: currentPageIndex) ?? pendingTargetCharOffset ?? 0
        viewportSize = newSize
        self.safeTop = safeTop
        self.safeBottom = safeBottom
        invalidateLayoutCache()
        repaginate(preservingCharOffset: anchor)
    }

    func updateConfig(_ mutate: (inout TypographyConfig) -> Void) {
        let anchor = layout?.charOffset(forPageIndex: currentPageIndex) ?? 0
        mutate(&config)
        config.save()
        invalidateLayoutCache()
        repaginate(preservingCharOffset: anchor)
    }

    /// Commits a seamless swipe/tap that already transitioned directly into a pre-cached adjacent chapter.
    func commitAdjacentChapter(chapterId: String, pageIndex: Int) {
        guard let targetLayout = layoutCache[chapterId] ?? (previousLayout?.chapterId == chapterId ? previousLayout : nil) ?? (nextLayout?.chapterId == chapterId ? nextLayout : nil) else {
            return
        }
        chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
        guard let targetChapter = chapters.first(where: { $0.id == chapterId }) ?? (try? bookRepo.fetchChapter(id: chapterId)) else {
            return
        }

        currentChapter = targetChapter
        if let cachedBody = bodyCache[chapterId] ?? (try? bookRepo.loadChapterBody(chapterId: chapterId)) {
            currentBodyText = cachedBody
            bodyCache[chapterId] = cachedBody
        }
        layout = targetLayout
        currentPageIndex = min(max(0, pageIndex), max(0, targetLayout.pageCount - 1))
        errorMessage = nil
        persistProgress()
        warmAdjacentLayouts()
        triggerPreloadIfNeeded(force: true)
    }

    func loadChapter(_ chapter: ChapterRecord, targetCharOffset: Int = 0, jumpToLastPage: Bool = false, forceRefetch: Bool = false) async {
        isLoading = true
        errorMessage = nil
        pendingJumpToLastPage = jumpToLastPage
        pendingTargetCharOffset = targetCharOffset
        pendingFailedChapter = nil

        do {
            let text: String
            if !forceRefetch, let memBody = bodyCache[chapter.id], !memBody.isEmpty {
                let fresh = (try? bookRepo.fetchChapter(id: chapter.id)) ?? chapter
                chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                currentChapter = fresh
                text = memBody
            } else if !forceRefetch, let cached = try bookRepo.loadChapterBody(chapterId: chapter.id), !cached.isEmpty {
                let fresh = (try? bookRepo.fetchChapter(id: chapter.id)) ?? chapter
                chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                currentChapter = fresh
                text = cached
                bodyCache[fresh.id] = cached
            } else {
                let extracted = try await contentService.fetchChapterContent(
                    chapterUrl: chapter.url,
                    bookTitle: book.title,
                    sourceRecord: sourceRecord,
                    highPriority: true
                )
                var updated = chapter
                if !extracted.title.isEmpty && (updated.title.isEmpty || updated.title == "未命名章节" || updated.title == "加载中…" || updated.title == "下一章") {
                    updated.title = extracted.title
                }
                if let prev = extracted.prevUrl { updated.prevUrl = prev }
                if let next = extracted.nextUrl { updated.nextUrl = next }
                let saved = try bookRepo.upsertChapter(updated)
                try bookRepo.saveChapterBody(chapterId: saved.id, text: extracted.body)
                chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                currentChapter = saved
                text = extracted.body
                bodyCache[saved.id] = extracted.body
                layoutCache.removeValue(forKey: saved.id)
            }

            currentBodyText = text
            isLoading = false
            repaginate(preservingCharOffset: jumpToLastPage ? Int.max : targetCharOffset)
            persistProgress()
            triggerPreloadIfNeeded(force: true)
        } catch FetchError.cloudflareChallenge(let url) {
            isLoading = false
            pendingFailedChapter = chapter
            challengeOrigin = .chapterLoad(
                chapter: chapter,
                targetCharOffset: targetCharOffset,
                jumpToLastPage: jumpToLastPage
            )
            challengeURL = url
            pauseAutoPaging()
            // Restore current layout view if user swiped onto boundary sentinel page
            refreshLayoutIdentityIfNeeded()
        } catch {
            isLoading = false
            pendingFailedChapter = chapter
            errorMessage = error.localizedDescription
            pauseAutoPaging()
            showToast("加载章节失败：\(error.localizedDescription)")
            refreshLayoutIdentityIfNeeded()
        }
    }

    func reloadCurrentChapter() async {
        guard let currentChapter else { return }
        let anchor = layout?.charOffset(forPageIndex: currentPageIndex) ?? 0
        await loadChapter(currentChapter, targetCharOffset: anchor, jumpToLastPage: false, forceRefetch: true)
    }

    func retryFailedChapter() async {
        if let failed = pendingFailedChapter {
            await loadChapter(failed, targetCharOffset: pendingTargetCharOffset ?? 0, jumpToLastPage: pendingJumpToLastPage)
        } else if let ch = currentChapter {
            await loadChapter(ch)
        } else {
            await start(initialChapterId: nil)
        }
    }

    func goNextChapter() async {
        guard let currentChapter else { return }
        guard !isLoading else { return }

        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }), idx + 1 < chapters.count {
            await loadChapter(chapters[idx + 1], targetCharOffset: 0, jumpToLastPage: false)
            return
        }
        // Fallback: only follow linked nextUrl in single-chapter browser mode (never past the end of a full TOC)
        if let nextUrl = validFallbackNavigationURL(currentChapter.nextUrl) {
            if let existing = chapters.first(where: { $0.url == nextUrl }) {
                await loadChapter(existing, targetCharOffset: 0, jumpToLastPage: false)
                return
            }
            let nextRecord = ChapterRecord(
                id: UUID().uuidString,
                bookId: book.id,
                orderIndex: (chapters.last?.orderIndex ?? currentChapter.orderIndex) + 1,
                title: "加载中…",
                url: nextUrl,
                prevUrl: currentChapter.url,
                nextUrl: nil,
                isCached: false,
                wordCount: 0,
                fetchedAt: nil
            )
            if let saved = try? bookRepo.upsertChapter(nextRecord) {
                chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                await loadChapter(saved, targetCharOffset: 0, jumpToLastPage: false)
            }
            return
        }

        pauseAutoPaging()
        showToast("已是最后一章")
        refreshLayoutIdentityIfNeeded()
    }

    func goPreviousChapter(jumpToLastPage: Bool = false) async {
        guard let currentChapter else { return }
        guard !isLoading else { return }

        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }), idx > 0 {
            await loadChapter(chapters[idx - 1], targetCharOffset: 0, jumpToLastPage: jumpToLastPage)
            return
        }
        if let prevUrl = validFallbackNavigationURL(currentChapter.prevUrl) {
            if let existing = chapters.first(where: { $0.url == prevUrl }) {
                await loadChapter(existing, targetCharOffset: 0, jumpToLastPage: jumpToLastPage)
                return
            }
            let prevRecord = ChapterRecord(
                id: UUID().uuidString,
                bookId: book.id,
                orderIndex: max(0, currentChapter.orderIndex - 1),
                title: "加载中…",
                url: prevUrl,
                prevUrl: nil,
                nextUrl: currentChapter.url,
                isCached: false,
                wordCount: 0,
                fetchedAt: nil
            )
            if let saved = try? bookRepo.upsertChapter(prevRecord) {
                chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                await loadChapter(saved, targetCharOffset: 0, jumpToLastPage: jumpToLastPage)
            }
            return
        }

        showToast("已是第一章")
        refreshLayoutIdentityIfNeeded()
    }

    func retryAfterChallenge() async {
        // Prevent any tap right as the sheet auto-dismisses from bleeding through onto the reader's right tap zone (+1 page)
        suppressTapUntil = Date().addingTimeInterval(0.75)
        let origin = challengeOrigin
        challengeOrigin = .none
        challengeURL = nil
        await preloadScheduler.resumeAfterChallenge()

        switch origin {
        case .tocRefresh:
            pendingTocRefreshAfterChallenge = false
            await refreshFullTocAndMetadata(silent: false)
        case .backgroundPreload:
            // Stay strictly on the current page without changing reading progress or reloading the current chapter
            triggerPreloadIfNeeded(force: true)
        case .chapterLoad(let target, let targetCharOffset, let jumpToLastPage):
            pendingFailedChapter = nil
            if target.id == currentChapter?.id, let layout {
                // Keep exact current reading position if retrying the active chapter
                let currentAnchor = layout.charOffset(forPageIndex: currentPageIndex)
                await loadChapter(target, targetCharOffset: currentAnchor, jumpToLastPage: false)
            } else {
                await loadChapter(target, targetCharOffset: targetCharOffset, jumpToLastPage: jumpToLastPage)
            }
        case .none:
            if pendingTocRefreshAfterChallenge {
                pendingTocRefreshAfterChallenge = false
                await refreshFullTocAndMetadata(silent: false)
            } else if let failed = pendingFailedChapter {
                pendingFailedChapter = nil
                await loadChapter(failed, targetCharOffset: pendingTargetCharOffset ?? 0, jumpToLastPage: pendingJumpToLastPage)
            } else if currentChapter == nil {
                await start(initialChapterId: nil)
            } else {
                // Current chapter is already loaded & displayed — only resume preloading, never advance page
                triggerPreloadIfNeeded(force: true)
            }
        }
    }

    // MARK: - Auto Page Turn

    func toggleAutoPaging() {
        if isAutoPaging {
            pauseAutoPaging()
            showToast("已关闭自动翻页")
        } else {
            startAutoPaging()
            showToast("已开启自动翻页（每 \(Int(config.autoPageIntervalSeconds)) 秒）")
        }
    }

    func startAutoPaging() {
        autoPageTask?.cancel()
        isAutoPaging = true
        autoPageTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isAutoPaging else { break }
                let delay = max(2.0, self.config.autoPageIntervalSeconds)
                try? await Task.sleep(for: .seconds(delay))
                if Task.isCancelled || !self.isAutoPaging { break }
                if self.isLoading || self.challengeURL != nil { continue }

                if let layout = self.layout, self.currentPageIndex + 1 < layout.pageCount {
                    self.currentPageIndex += 1
                } else if self.hasNextChapter {
                    await self.goNextChapter()
                } else {
                    self.pauseAutoPaging()
                    self.showToast("已读至全书末尾")
                    break
                }
            }
        }
    }

    func pauseAutoPaging() {
        isAutoPaging = false
        autoPageTask?.cancel()
        autoPageTask = nil
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled {
                self?.toastMessage = nil
            }
        }
    }

    func stopPreloading() {
        pauseAutoPaging()
        toastTask?.cancel()
        Task {
            await preloadScheduler.cancelAll()
        }
    }

    func addToBookshelf() {
        guard !book.inBookshelf else { return }
        book.inBookshelf = true
        try? bookRepo.setInBookshelf(bookId: book.id, inBookshelf: true)
        showToast("已加入书架")
    }

    func discardTrialBook() {
        guard !book.inBookshelf else { return }
        stopPreloading()
        try? bookRepo.deleteBook(id: book.id)
    }

    // MARK: - Private Helpers

    private func refreshLayoutIdentityIfNeeded() {
        pageResetToken = UUID()
    }

    private func invalidateLayoutCache() {
        layoutCache.removeAll()
        previousLayout = nil
        nextLayout = nil
    }

    private func storeCachedLayout(_ chapterLayout: ChapterLayout, body: String?) {
        let id = chapterLayout.chapterId
        layoutCache[id] = chapterLayout
        if let body { bodyCache[id] = body }
        cacheOrder.removeAll(where: { $0 == id })
        cacheOrder.append(id)
        if cacheOrder.count > maxCachedChapters {
            let oldest = cacheOrder.removeFirst()
            if oldest != currentChapter?.id && oldest != previousLayout?.chapterId && oldest != nextLayout?.chapterId {
                layoutCache.removeValue(forKey: oldest)
                bodyCache.removeValue(forKey: oldest)
            }
        }
    }

    private func buildOrFetchLayout(for chapter: ChapterRecord) -> ChapterLayout? {
        guard viewportSize.width > 50, viewportSize.height > 50 else { return nil }
        if let cached = layoutCache[chapter.id] {
            return cached
        }
        guard let body = bodyCache[chapter.id] ?? (try? bookRepo.loadChapterBody(chapterId: chapter.id)), !body.isEmpty else {
            return nil
        }
        let freshChapter = (try? bookRepo.fetchChapter(id: chapter.id)) ?? chapter
        let built = PaginationEngine.paginate(
            chapterId: freshChapter.id,
            title: freshChapter.title,
            body: body,
            viewportSize: viewportSize,
            safeTop: safeTop,
            safeBottom: safeBottom,
            config: config
        )
        storeCachedLayout(built, body: body)
        return built
    }

    private func warmAdjacentLayouts() {
        guard let currentChapter, viewportSize.width > 50, viewportSize.height > 50 else {
            previousLayout = nil
            nextLayout = nil
            return
        }

        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }) {
            if idx > 0 {
                previousLayout = buildOrFetchLayout(for: chapters[idx - 1])
            } else if let prevUrl = validFallbackNavigationURL(currentChapter.prevUrl),
                      let prevCh = chapters.first(where: { $0.url == prevUrl }) {
                previousLayout = buildOrFetchLayout(for: prevCh)
            } else {
                previousLayout = nil
            }

            if idx + 1 < chapters.count {
                nextLayout = buildOrFetchLayout(for: chapters[idx + 1])
            } else if let nextUrl = validFallbackNavigationURL(currentChapter.nextUrl),
                      let nextCh = chapters.first(where: { $0.url == nextUrl }) {
                nextLayout = buildOrFetchLayout(for: nextCh)
            } else {
                nextLayout = nil
            }
        } else {
            previousLayout = nil
            nextLayout = nil
        }
    }

    private func repaginate(preservingCharOffset charOffset: Int) {
        guard let currentChapter, viewportSize.width > 50, viewportSize.height > 50 else { return }
        let newLayout: ChapterLayout
        if let cached = layoutCache[currentChapter.id] {
            newLayout = cached
        } else {
            newLayout = PaginationEngine.paginate(
                chapterId: currentChapter.id,
                title: currentChapter.title,
                body: currentBodyText,
                viewportSize: viewportSize,
                safeTop: safeTop,
                safeBottom: safeBottom,
                config: config
            )
            storeCachedLayout(newLayout, body: currentBodyText)
        }
        layout = newLayout
        if charOffset == Int.max {
            currentPageIndex = max(0, newLayout.pageCount - 1)
        } else {
            currentPageIndex = newLayout.pageIndex(forCharOffset: charOffset)
        }
        warmAdjacentLayouts()
    }

    private func persistProgress() {
        guard let currentChapter, let layout else { return }
        let offset = layout.charOffset(forPageIndex: currentPageIndex)
        let fraction = layout.progressFraction(forPageIndex: currentPageIndex)
        let progress = ReadingProgressRecord(
            bookId: book.id,
            chapterId: currentChapter.id,
            chapterUrl: currentChapter.url,
            chapterTitle: currentChapter.title,
            charOffset: offset,
            chapterPercent: fraction,
            updatedAt: Date().timeIntervalSince1970
        )
        try? bookRepo.saveProgress(progress)
    }

    private func triggerPreloadIfNeeded(force: Bool = false) {
        guard let currentChapter, let layout else { return }
        let remainingPages = max(0, layout.pageCount - 1 - currentPageIndex)
        guard force || remainingPages <= 2 else { return }

        var upcoming: [ChapterRecord] = []
        if let idx = chapters.firstIndex(where: { $0.id == currentChapter.id }), idx + 1 < chapters.count {
            let upper = min(chapters.count, idx + 3)
            upcoming = Array(chapters[(idx + 1)..<upper])
        } else if let nextUrl = validFallbackNavigationURL(currentChapter.nextUrl) {
            // Browser single-chapter mode only: materialize next chapter record and preload it ahead of time.
            if let existing = chapters.first(where: { $0.url == nextUrl }) {
                upcoming = [existing]
            } else {
                let placeholder = ChapterRecord(
                    id: UUID().uuidString,
                    bookId: book.id,
                    orderIndex: (chapters.last?.orderIndex ?? currentChapter.orderIndex) + 1,
                    title: "下一章",
                    url: nextUrl,
                    prevUrl: currentChapter.url,
                    nextUrl: nil,
                    isCached: false,
                    wordCount: 0,
                    fetchedAt: nil
                )
                if let saved = try? bookRepo.upsertChapter(placeholder) {
                    chapters = (try? bookRepo.fetchChapters(bookId: book.id)) ?? chapters
                    upcoming = [saved]
                }
            }
        }

        guard !upcoming.isEmpty else { return }

        let book = self.book
        let source = self.sourceRecord
        Task {
            await preloadScheduler.scheduleNextChapters(
                book: book,
                chapters: upcoming,
                source: source,
                onChapterCached: { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.chapters = (try? self.bookRepo.fetchChapters(bookId: self.book.id)) ?? self.chapters
                        self.warmAdjacentLayouts()
                    }
                },
                onChallenge: { [weak self] url in
                    Task { @MainActor [weak self] in
                        guard let self, self.challengeURL == nil else { return }
                        self.challengeOrigin = .backgroundPreload
                        self.challengeURL = url
                    }
                }
            )
        }
    }
}
