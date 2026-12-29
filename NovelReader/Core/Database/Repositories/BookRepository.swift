import Foundation
import CryptoKit
import GRDB

final class BookRepository: @unchecked Sendable {
    private let writer: any DatabaseWriter

    init(database: DatabaseManager) {
        self.writer = database.writer
    }

    // MARK: - Books

    func fetchBookshelf() throws -> [BookshelfItem] {
        try writer.read { db in
            let books = try BookRecord
                .filter(Column("in_bookshelf") == true && Column("deleted_at") == nil)
                .order(Column("is_pinned").desc, Column("last_read_at").desc)
                .fetchAll(db)

            return try books.map { book in
                let progress = try ReadingProgressRecord.fetchOne(db, key: book.id)
                let chapterCount = try ChapterRecord
                    .filter(Column("book_id") == book.id)
                    .fetchCount(db)
                var currentChapterIndex: Int? = nil
                if let progress {
                    if let idx = try Int.fetchOne(
                        db,
                        sql: "SELECT order_index FROM chapters WHERE id = ? LIMIT 1",
                        arguments: [progress.chapterId]
                    ) {
                        currentChapterIndex = idx
                    } else if let idx = try Int.fetchOne(
                        db,
                        sql: "SELECT order_index FROM chapters WHERE book_id = ? AND url = ? LIMIT 1",
                        arguments: [book.id, progress.chapterUrl]
                    ) {
                        currentChapterIndex = idx
                    }
                }
                let cachedCount = try ChapterRecord
                    .filter(Column("book_id") == book.id && Column("is_cached") == true)
                    .fetchCount(db)
                let cacheBytes = try Int64.fetchOne(
                    db,
                    sql: """
                    SELECT COALESCE(SUM(cb.byte_size), 0)
                    FROM chapter_bodies cb
                    JOIN chapters c ON c.id = cb.chapter_id
                    WHERE c.book_id = ?
                    """,
                    arguments: [book.id]
                ) ?? 0
                return BookshelfItem(
                    book: book,
                    progress: progress,
                    chapterCount: chapterCount,
                    currentChapterIndex: currentChapterIndex,
                    cachedChapters: cachedCount,
                    cacheBytes: cacheBytes
                )
            }
        }
    }

    func fetchBook(id: String) throws -> BookRecord? {
        try writer.read { db in
            try BookRecord.fetchOne(db, key: id)
        }
    }

    func findBook(sourceId: String, bookUrl: String) throws -> BookRecord? {
        try writer.read { db in
            try BookRecord
                .filter(Column("source_id") == sourceId && Column("book_url") == bookUrl && Column("deleted_at") == nil)
                .fetchOne(db)
        }
    }

    /// Finds an existing bookshelf book with the same normalized title (Traditional/Simplified agnostic)
    /// and compatible author from a different source/URL to prevent accidental duplicate entries.
    func findDuplicateBookOnBookshelf(
        title: String,
        author: String?,
        excludingSourceId: String,
        excludingBookUrl: String
    ) throws -> BookRecord? {
        let targetTitle = Self.normalizeBookKey(title)
        guard !targetTitle.isEmpty else { return nil }
        let targetAuthor = Self.normalizeBookKey(author ?? "")

        let bookshelfBooks = try writer.read { db in
            try BookRecord
                .filter(Column("in_bookshelf") == true && Column("deleted_at") == nil)
                .order(Column("last_read_at").desc)
                .fetchAll(db)
        }

        return bookshelfBooks.first { existing in
            if existing.sourceId == excludingSourceId && existing.bookUrl == excludingBookUrl {
                return false
            }
            guard Self.normalizeBookKey(existing.title) == targetTitle else { return false }
            let existingAuthor = Self.normalizeBookKey(existing.author ?? "")
            if targetAuthor.isEmpty || existingAuthor.isEmpty {
                return true
            }
            return existingAuthor == targetAuthor
                || existingAuthor.contains(targetAuthor)
                || targetAuthor.contains(existingAuthor)
        }
    }

    /// Switches an existing book record to a new source/URL and clears old chapters so the reader reloads
    /// the new source's TOC while preserving `reading_progress` for chapter-title resume.
    func switchBookSourceForDuplicate(
        bookId: String,
        newSourceId: String,
        newBookUrl: String,
        author: String?,
        coverUrl: String?,
        intro: String?,
        latestChapterTitle: String?
    ) throws -> BookRecord? {
        try writer.write { db in
            guard var book = try BookRecord.fetchOne(db, key: bookId) else { return nil }
            try db.execute(
                sql: "DELETE FROM chapter_bodies WHERE chapter_id IN (SELECT id FROM chapters WHERE book_id = ?)",
                arguments: [bookId]
            )
            try db.execute(sql: "DELETE FROM chapters WHERE book_id = ?", arguments: [bookId])

            let now = Date().timeIntervalSince1970
            book.sourceId = newSourceId
            book.bookUrl = newBookUrl
            book.tocUrl = nil
            book.inBookshelf = true
            book.totalChapters = 0
            if let author, !author.isEmpty, (book.author ?? "").isEmpty { book.author = author }
            if let coverUrl, !coverUrl.isEmpty, (book.coverUrl ?? "").isEmpty { book.coverUrl = coverUrl }
            if let intro, !intro.isEmpty, (book.intro ?? "").isEmpty { book.intro = intro }
            if let latestChapterTitle, !latestChapterTitle.isEmpty {
                book.latestChapterTitle = latestChapterTitle
                book.latestChapterAt = now
            }
            book.lastReadAt = now
            book.updatedAt = now
            try book.update(db)
            return book
        }
    }

    private static func normalizeBookKey(_ raw: String) -> String {
        TextCleaner.convertTraditionalToSimplified(raw)
            .lowercased()
            .replacingOccurrences(of: #"[\s《》【】\[\]()（）:：\-—_.,，。!?！？·・]+"#, with: "", options: .regularExpression)
    }

    func saveBook(_ book: BookRecord) throws {
        try writer.write { db in
            try book.save(db)
        }
    }

    func setInBookshelf(bookId: String, inBookshelf: Bool) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE books SET in_bookshelf = ?, updated_at = ? WHERE id = ?",
                arguments: [inBookshelf, Date().timeIntervalSince1970, bookId]
            )
        }
    }

    func setPinned(bookId: String, pinned: Bool) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE books SET is_pinned = ?, updated_at = ? WHERE id = ?",
                arguments: [pinned, Date().timeIntervalSince1970, bookId]
            )
        }
    }

    func deleteBook(id: String) throws {
        try writer.write { db in
            _ = try BookRecord.deleteOne(db, key: id)
        }
    }

    // MARK: - Chapters

    func fetchChapters(bookId: String) throws -> [ChapterRecord] {
        try writer.read { db in
            try ChapterRecord
                .filter(Column("book_id") == bookId)
                .order(Column("order_index").asc)
                .fetchAll(db)
        }
    }

    func fetchChapter(id: String) throws -> ChapterRecord? {
        try writer.read { db in
            try ChapterRecord.fetchOne(db, key: id)
        }
    }

    func findChapter(bookId: String, url: String) throws -> ChapterRecord? {
        try writer.read { db in
            try ChapterRecord
                .filter(Column("book_id") == bookId && Column("url") == url)
                .fetchOne(db)
        }
    }

    func upsertChapter(_ chapter: ChapterRecord) throws -> ChapterRecord {
        try writer.write { db in
            if var existing = try ChapterRecord
                .filter(Column("book_id") == chapter.bookId && Column("url") == chapter.url)
                .fetchOne(db) {
                existing.title = chapter.title.isEmpty ? existing.title : chapter.title
                if let prev = chapter.prevUrl, !prev.isEmpty { existing.prevUrl = prev }
                if let next = chapter.nextUrl, !next.isEmpty { existing.nextUrl = next }
                try existing.update(db)
                return existing
            } else {
                try chapter.insert(db)
                let count = try ChapterRecord.filter(Column("book_id") == chapter.bookId).fetchCount(db)
                let now = Date().timeIntervalSince1970
                let oldLatest = try String.fetchOne(
                    db,
                    sql: "SELECT latest_chapter_title FROM books WHERE id = ?",
                    arguments: [chapter.bookId]
                )
                if (oldLatest ?? "") != chapter.title {
                    try db.execute(
                        sql: "UPDATE books SET total_chapters = MAX(total_chapters, ?), latest_chapter_title = ?, updated_at = ?, latest_chapter_at = ? WHERE id = ?",
                        arguments: [count, chapter.title, now, now, chapter.bookId]
                    )
                } else {
                    try db.execute(
                        sql: "UPDATE books SET total_chapters = MAX(total_chapters, ?), latest_chapter_title = ?, updated_at = ? WHERE id = ?",
                        arguments: [count, chapter.title, now, chapter.bookId]
                    )
                }
                return chapter
            }
        }
    }

    func upsertChapters(bookId: String, tocItems: [(title: String, url: String)]) throws -> [ChapterRecord] {
        try writer.write { db in
            let existingRows = try ChapterRecord
                .filter(Column("book_id") == bookId)
                .fetchAll(db)
            let existingByUrl = Dictionary(
                uniqueKeysWithValues: existingRows.map { ($0.url, $0) }
            )

            // Deduplicate incoming TOC while preserving order
            var uniqueItems: [(title: String, url: String)] = []
            uniqueItems.reserveCapacity(tocItems.count)
            var seenUrls = Set<String>()
            for item in tocItems {
                if !seenUrls.contains(item.url) {
                    seenUrls.insert(item.url)
                    uniqueItems.append(item)
                }
            }

            // When syncing a real multi-chapter TOC, prune stale/garbage chapters no longer in the catalog
            // so old wrong links never interleave with the refreshed TOC.
            if uniqueItems.count >= 2 {
                for old in existingRows where !seenUrls.contains(old.url) {
                    _ = try ChapterRecord.deleteOne(db, key: old.id)
                }
            }

            var result: [ChapterRecord] = []
            result.reserveCapacity(uniqueItems.count)

            for (index, item) in uniqueItems.enumerated() {
                let prevUrl = index > 0 ? uniqueItems[index - 1].url : nil
                let nextUrl = index + 1 < uniqueItems.count ? uniqueItems[index + 1].url : nil

                if var existing = existingByUrl[item.url] {
                    existing.orderIndex = index
                    existing.title = item.title
                    existing.prevUrl = prevUrl
                    existing.nextUrl = nextUrl
                    try existing.update(db)
                    result.append(existing)
                } else {
                    let record = ChapterRecord(
                        id: UUID().uuidString,
                        bookId: bookId,
                        orderIndex: index,
                        title: item.title,
                        url: item.url,
                        prevUrl: prevUrl,
                        nextUrl: nextUrl,
                        isCached: false,
                        wordCount: 0,
                        fetchedAt: nil
                    )
                    try record.insert(db)
                    result.append(record)
                }
            }

            if let lastTitle = result.last?.title {
                let now = Date().timeIntervalSince1970
                let oldLatest = try String.fetchOne(
                    db,
                    sql: "SELECT latest_chapter_title FROM books WHERE id = ?",
                    arguments: [bookId]
                )
                if (oldLatest ?? "") != lastTitle {
                    // Newest chapter changed → stamp the "更新时间" shown on the bookshelf row.
                    try db.execute(
                        sql: "UPDATE books SET total_chapters = ?, latest_chapter_title = ?, updated_at = ?, latest_chapter_at = ? WHERE id = ?",
                        arguments: [result.count, lastTitle, now, now, bookId]
                    )
                } else {
                    try db.execute(
                        sql: "UPDATE books SET total_chapters = ?, latest_chapter_title = ?, updated_at = ? WHERE id = ?",
                        arguments: [result.count, lastTitle, now, bookId]
                    )
                }
            }
            return result
        }
    }

    /// Deletes specific chapters (and their cached bodies) from a book, re-indexes remaining chapters, and updates book totals.
    func deleteChapters(bookId: String, chapterIds: [String]) throws -> [ChapterRecord] {
        guard !chapterIds.isEmpty else {
            return try fetchChapters(bookId: bookId)
        }
        return try writer.write { db in
            let idSet = Set(chapterIds)
            for id in idSet {
                try db.execute(sql: "DELETE FROM chapter_bodies WHERE chapter_id = ?", arguments: [id])
                _ = try ChapterRecord.deleteOne(db, key: id)
            }

            var remaining = try ChapterRecord
                .filter(Column("book_id") == bookId)
                .order(Column("order_index").asc)
                .fetchAll(db)

            for index in remaining.indices {
                let prevUrl = index > 0 ? remaining[index - 1].url : nil
                let nextUrl = index + 1 < remaining.count ? remaining[index + 1].url : nil
                if remaining[index].orderIndex != index
                    || remaining[index].prevUrl != prevUrl
                    || remaining[index].nextUrl != nextUrl {
                    remaining[index].orderIndex = index
                    remaining[index].prevUrl = prevUrl
                    remaining[index].nextUrl = nextUrl
                    try remaining[index].update(db)
                }
            }

            try db.execute(
                sql: "UPDATE books SET total_chapters = ?, latest_chapter_title = ?, updated_at = ? WHERE id = ?",
                arguments: [remaining.count, remaining.last?.title, Date().timeIntervalSince1970, bookId]
            )
            return remaining
        }
    }

    // MARK: - Chapter Bodies

    func saveChapterBody(chapterId: String, text: String) throws {
        let compressed = BodyCompression.compress(text)
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let now = Date().timeIntervalSince1970

        try writer.write { db in
            let body = ChapterBodyRecord(
                chapterId: chapterId,
                contentBlob: compressed,
                contentHash: hash,
                byteSize: compressed.count,
                lastAccessedAt: now
            )
            try body.save(db)
            try db.execute(
                sql: "UPDATE chapters SET is_cached = 1, word_count = ?, fetched_at = ? WHERE id = ?",
                arguments: [text.count, now, chapterId]
            )
        }
    }

    func loadChapterBody(chapterId: String) throws -> String? {
        let body: ChapterBodyRecord? = try writer.read { db in
            try ChapterBodyRecord.fetchOne(db, key: chapterId)
        }
        guard let body else { return nil }
        let text = BodyCompression.decompress(body.contentBlob)
        try? writer.write { db in
            try db.execute(
                sql: "UPDATE chapter_bodies SET last_accessed_at = ? WHERE chapter_id = ?",
                arguments: [Date().timeIntervalSince1970, chapterId]
            )
        }
        return text
    }

    func clearBookCache(bookId: String) throws {
        try writer.write { db in
            // Protect builtin sample & imported local TXT/EPUB books whose bodies only live locally.
            if let sourceId = try String.fetchOne(db, sql: "SELECT source_id FROM books WHERE id = ?", arguments: [bookId]),
               sourceId == "builtin" || sourceId == "local" {
                return
            }
            try db.execute(
                sql: """
                DELETE FROM chapter_bodies
                WHERE chapter_id IN (SELECT id FROM chapters WHERE book_id = ?)
                """,
                arguments: [bookId]
            )
            try db.execute(
                sql: "UPDATE chapters SET is_cached = 0 WHERE book_id = ?",
                arguments: [bookId]
            )
        }
    }

    func totalCacheBytes() throws -> Int64 {
        try writer.read { db in
            try Int64.fetchOne(
                db,
                sql: """
                SELECT COALESCE(SUM(cb.byte_size), 0)
                FROM chapter_bodies cb
                JOIN chapters c ON c.id = cb.chapter_id
                JOIN books b ON b.id = c.book_id
                WHERE b.source_id NOT IN ('builtin', 'local')
                """
            ) ?? 0
        }
    }

    /// Drops cached chapter bodies for online books only (preserves builtin & imported local TXT/EPUB books).
    /// Returns freed bytes.
    @discardableResult
    func clearAllChapterCaches() throws -> Int64 {
        try writer.write { db in
            let bytes = try Int64.fetchOne(
                db,
                sql: """
                SELECT COALESCE(SUM(cb.byte_size), 0)
                FROM chapter_bodies cb
                JOIN chapters c ON c.id = cb.chapter_id
                JOIN books b ON b.id = c.book_id
                WHERE b.source_id NOT IN ('builtin', 'local')
                """
            ) ?? 0
            try db.execute(
                sql: """
                DELETE FROM chapter_bodies
                WHERE chapter_id IN (
                    SELECT c.id FROM chapters c
                    JOIN books b ON b.id = c.book_id
                    WHERE b.source_id NOT IN ('builtin', 'local')
                )
                """
            )
            try db.execute(
                sql: """
                UPDATE chapters SET is_cached = 0, fetched_at = NULL, word_count = 0
                WHERE book_id IN (SELECT id FROM books WHERE source_id NOT IN ('builtin', 'local'))
                """
            )
            return bytes
        }
    }

    // MARK: - Local Book Import & Backup Restore

    func importLocalBook(
        book: BookRecord,
        chapters: [(title: String, body: String)]
    ) throws -> BookRecord {
        let now = Date().timeIntervalSince1970
        return try writer.write { db in
            try db.execute(
                sql: "DELETE FROM chapter_bodies WHERE chapter_id IN (SELECT id FROM chapters WHERE book_id = ?)",
                arguments: [book.id]
            )
            try db.execute(sql: "DELETE FROM chapters WHERE book_id = ?", arguments: [book.id])

            var savedBook = book
            savedBook.totalChapters = chapters.count
            savedBook.latestChapterTitle = chapters.last?.title
            savedBook.latestChapterAt = now
            savedBook.updatedAt = now
            try savedBook.save(db)

            for (index, item) in chapters.enumerated() {
                let chId = "\(book.id)#\(index)"
                let url = "\(book.bookUrl)#\(index)"
                let prevUrl = index > 0 ? "\(book.bookUrl)#\(index - 1)" : nil
                let nextUrl = index + 1 < chapters.count ? "\(book.bookUrl)#\(index + 1)" : nil

                let chapter = ChapterRecord(
                    id: chId,
                    bookId: book.id,
                    orderIndex: index,
                    title: item.title,
                    url: url,
                    prevUrl: prevUrl,
                    nextUrl: nextUrl,
                    isCached: true,
                    wordCount: item.body.count,
                    fetchedAt: now
                )
                try chapter.insert(db)

                let compressed = BodyCompression.compress(item.body)
                let hash = SHA256.hash(data: Data(item.body.utf8)).map { String(format: "%02x", $0) }.joined()
                let bodyRecord = ChapterBodyRecord(
                    chapterId: chId,
                    contentBlob: compressed,
                    contentHash: hash,
                    byteSize: compressed.count,
                    lastAccessedAt: now
                )
                try bodyRecord.save(db)
            }

            return savedBook
        }
    }

    func fetchAllProgresses() throws -> [ReadingProgressRecord] {
        try writer.read { db in
            try ReadingProgressRecord.fetchAll(db)
        }
    }

    func restoreBooksAndProgresses(
        books: [BookRecord],
        progresses: [ReadingProgressRecord]
    ) throws {
        try writer.write { db in
            for book in books {
                try book.save(db)
            }
            for progress in progresses {
                try progress.save(db)
            }
        }
    }

    // MARK: - Reading Progress

    func fetchProgress(bookId: String) throws -> ReadingProgressRecord? {
        try writer.read { db in
            try ReadingProgressRecord.fetchOne(db, key: bookId)
        }
    }

    func saveProgress(_ progress: ReadingProgressRecord) throws {
        try writer.write { db in
            try progress.save(db)
            try db.execute(
                sql: "UPDATE books SET last_read_at = ?, updated_at = ? WHERE id = ?",
                arguments: [progress.updatedAt, progress.updatedAt, progress.bookId]
            )
        }
    }

    // MARK: - Sample Seed

    func seedSampleBookIfNeeded() throws {
        let count = try writer.read { db in
            try BookRecord.fetchCount(db)
        }
        guard count == 0 else { return }

        let now = Date().timeIntervalSince1970
        let bookId = "builtin:sample-book"
        let sampleBook = BookRecord(
            id: bookId,
            sourceId: "builtin",
            bookUrl: "local://sample-book",
            tocUrl: nil,
            title: "山海旧闻（排版示例）",
            author: "内置示例",
            coverUrl: nil,
            intro: "用于快速体验 CoreText 原生真分页、字号行距调整、字符偏移锚定与繁简切换的离线示例书。",
            inBookshelf: true,
            isPinned: false,
            totalChapters: 2,
            latestChapterTitle: "第二章 渡口夜雨",
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        try saveBook(sampleBook)

        let ch1 = ChapterRecord(
            id: "builtin:sample-ch-1",
            bookId: bookId,
            orderIndex: 0,
            title: "第一章 雾起青石巷",
            url: "local://sample-book/1",
            prevUrl: nil,
            nextUrl: "local://sample-book/2",
            isCached: true,
            wordCount: 0,
            fetchedAt: now
        )
        let ch2 = ChapterRecord(
            id: "builtin:sample-ch-2",
            bookId: bookId,
            orderIndex: 1,
            title: "第二章 渡口夜雨",
            url: "local://sample-book/2",
            prevUrl: "local://sample-book/1",
            nextUrl: nil,
            isCached: true,
            wordCount: 0,
            fetchedAt: now
        )
        _ = try upsertChapter(ch1)
        _ = try upsertChapter(ch2)

        let paragraphs1 = [
            "秋末的薄霧沿著青石巷口緩緩漫上來，屋簷下的燈籠在微風裡輕輕晃動，把潮濕的石板照出一層溫潤的琥珀色。",
            "陳硯合上手裡的舊書，推開半掩的木門。巷子深處傳來更夫的梆子聲，一聲長，兩聲短，像是把整座小城的喧囂都收進了夜色裡。",
            "這是一段專門用來測試 CoreText 原生分頁引擎的長文示範。無論你在底部排版面板裡調整字號、行距、段間距，還是切換護眼紙張、深灰或 OLED 純黑主題，系統都會按精確的 UTF-16 字符偏移量重新計算每一頁的起止範圍，保證不會切斷半行文字，也不會丟失你正在閱讀的那一句。",
            "你還可以打開「繁轉簡」開關：資料庫裡保存的永遠是原始正文，顯示層會透過系統 ICU 轉換即時呈現簡體中文，開關隨時切換，不污染本地快取。",
            "向右輕掃或點擊螢幕左側可返回上一頁，向左輕掃或點擊螢幕右側進入下一頁，點擊螢幕中央呼出閱讀菜單。翻過本章最後一頁時，閱讀器會無縫銜接至下一章第一頁。",
            "街角的茶鋪還亮著一盞昏黃的油燈，掌櫃正拿著抹布擦拭最後一張八仙桌。聽見腳步聲，他抬起頭笑道：「這麼晚還出門，渡口今晚怕是要起大風。」",
            "陳硯點了點頭，從袖中取出一枚銅錢放在桌上，轉身沒入漸濃的秋霧之中。遠處江面傳來低沉的汽笛聲，像是某種久別重逢的信號。"
        ].joined(separator: "\n\n")

        let paragraphs2 = [
            "亥時剛過，細雨便順著江風斜斜地落了下來。渡口的木棧道被雨水打濕，踩上去發出沉悶而清晰的聲響。",
            "泊在岸邊的烏篷船點著一盞防風馬燈，船頭坐著位披蓑衣的老人，正慢條斯理地往煙斗裡填著旱煙。",
            "「去對岸？」老人沒有抬頭，聲音卻穿透了雨聲。",
            "「去白鷺洲。」陳硯收起油紙傘，一步跨上船板，船身微微一沉，隨即平穩下來。",
            "江心水氣氤氳，兩岸的燈火漸漸退成一條模糊的光帶。若是使用瀏覽器瀏覽任意網頁文章或章節頁面，在進入正文後點擊頂部的「原生分頁閱讀」，即可將正文導入這套分頁閱讀器；遇到網站人機驗證時，App 會自動切回可見瀏覽器讓你手動完成驗證，通過後立即恢復流暢翻頁。",
            "在「書源」分頁中，你也可以直接導入標準 Legado（閱讀 3.0）JSON 書源，統一複用這套資料庫、淨化規則與原生排版引擎。"
        ].joined(separator: "\n\n")

        try saveChapterBody(chapterId: ch1.id, text: paragraphs1)
        try saveChapterBody(chapterId: ch2.id, text: paragraphs2)
    }
}
