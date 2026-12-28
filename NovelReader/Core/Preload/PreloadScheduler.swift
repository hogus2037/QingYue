import Foundation

/// Serial, rate-limited background chapter preloader that pauses automatically if Cloudflare challenge is encountered.
actor PreloadScheduler {
    private let contentService: SourceContentService
    private let bookRepo: BookRepository
    private var inFlightURLs: Set<String> = []
    private var lastFetchAt: Date = .distantPast
    private var isPausedForChallenge = false
    private var queueTask: Task<Void, Never>?

    init(contentService: SourceContentService, bookRepo: BookRepository) {
        self.contentService = contentService
        self.bookRepo = bookRepo
    }

    func resumeAfterChallenge() {
        isPausedForChallenge = false
    }

    func cancelAll() {
        queueTask?.cancel()
        queueTask = nil
        inFlightURLs.removeAll()
    }

    func scheduleNextChapters(
        book: BookRecord,
        chapters: [ChapterRecord],
        source: BookSourceRecord?,
        onChapterCached: (@Sendable (ChapterRecord) -> Void)? = nil,
        onChallenge: @escaping @Sendable (URL) -> Void
    ) {
        guard !isPausedForChallenge else { return }
        let targets = chapters.filter { !$0.isCached && !inFlightURLs.contains($0.url) }
        guard !targets.isEmpty else { return }

        let intervalMs = max(800, source?.minRequestIntervalMs ?? 1500)
        for ch in targets { inFlightURLs.insert(ch.url) }

        queueTask?.cancel()
        queueTask = Task {
            for chapter in targets {
                if Task.isCancelled || self.isPausedForChallenge { break }
                if (try? bookRepo.loadChapterBody(chapterId: chapter.id)) != nil {
                    self.inFlightURLs.remove(chapter.url)
                    onChapterCached?(chapter)
                    continue
                }

                // Enforce serial rate limit to avoid tripping site rate limits / CF challenges
                let elapsed = Date().timeIntervalSince(self.lastFetchAt)
                let required = Double(intervalMs) / 1000.0
                if elapsed < required {
                    try? await Task.sleep(for: .seconds(required - elapsed))
                }
                if Task.isCancelled { break }

                do {
                    self.lastFetchAt = Date()
                    let extracted = try await contentService.fetchChapterContent(
                        chapterUrl: chapter.url,
                        bookTitle: book.title,
                        sourceRecord: source
                    )
                    var updated = chapter
                    if !extracted.title.isEmpty && (updated.title.isEmpty || updated.title == "下一章" || updated.title == "加载中…" || updated.title == "未命名章节") {
                        updated.title = extracted.title
                    }
                    if let next = extracted.nextUrl { updated.nextUrl = next }
                    if let prev = extracted.prevUrl { updated.prevUrl = prev }
                    let saved = try bookRepo.upsertChapter(updated)
                    try bookRepo.saveChapterBody(chapterId: saved.id, text: extracted.body)
                    self.inFlightURLs.remove(chapter.url)
                    onChapterCached?(saved)
                } catch FetchError.cloudflareChallenge(let challengeURL) {
                    self.isPausedForChallenge = true
                    self.inFlightURLs.remove(chapter.url)
                    onChallenge(challengeURL)
                    break
                } catch {
                    self.inFlightURLs.remove(chapter.url)
                }
            }
        }
    }
}
