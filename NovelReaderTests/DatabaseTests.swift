import XCTest
@testable import NovelReader

final class DatabaseTests: XCTestCase {
    func testBodyCompressionRoundTrip() {
        let short = "短文本测试"
        let shortCompressed = BodyCompression.compress(short)
        XCTAssertEqual(BodyCompression.decompress(shortCompressed), short)

        let paragraph = "秋末的薄雾沿着青石巷口缓缓漫上来，屋檐下的灯笼在微风里轻轻晃动，把潮湿的石板照出一层温润的琥珀色。\n\n"
        let longChapter = String(repeating: paragraph, count: 60)
        let compressed = BodyCompression.compress(longChapter)
        XCTAssertLessThan(compressed.count, longChapter.utf8.count)
        XCTAssertEqual(BodyCompression.decompress(compressed), longChapter)
    }

    func testBookLifecycleCascadeAndProgress() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)
        let now = Date().timeIntervalSince1970

        let book = BookRecord(
            id: "book-1",
            sourceId: "https://example.com",
            bookUrl: "https://example.com/book/82888",
            tocUrl: nil,
            title: "测试小说",
            author: "作者甲",
            coverUrl: nil,
            intro: nil,
            inBookshelf: true,
            isPinned: false,
            totalChapters: 0,
            latestChapterTitle: nil,
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        try bookRepo.saveBook(book)

        let chapters = try bookRepo.upsertChapters(bookId: book.id, tocItems: [
            (title: "第一章 初遇", url: "https://example.com/txt/82888/1"),
            (title: "第二章 启程", url: "https://example.com/txt/82888/2")
        ])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters[0].nextUrl, "https://example.com/txt/82888/2")
        XCTAssertEqual(chapters[1].prevUrl, "https://example.com/txt/82888/1")

        let content = String(repeating: "这是一段正文内容用于测试缓存与读取。\n\n", count: 30)
        try bookRepo.saveChapterBody(chapterId: chapters[0].id, text: content)
        XCTAssertEqual(try bookRepo.loadChapterBody(chapterId: chapters[0].id), content)

        let progress = ReadingProgressRecord(
            bookId: book.id,
            chapterId: chapters[0].id,
            chapterUrl: chapters[0].url,
            chapterTitle: chapters[0].title,
            charOffset: 312,
            chapterPercent: 0.45,
            updatedAt: now
        )
        try bookRepo.saveProgress(progress)

        let fetchedProgress = try bookRepo.fetchProgress(bookId: book.id)
        XCTAssertEqual(fetchedProgress?.charOffset, 312)

        let shelf = try bookRepo.fetchBookshelf()
        XCTAssertEqual(shelf.count, 1)
        XCTAssertEqual(shelf[0].cachedChapters, 1)
        XCTAssertGreaterThan(shelf[0].cacheBytes, 0)

        try bookRepo.clearBookCache(bookId: book.id)
        XCTAssertNil(try bookRepo.loadChapterBody(chapterId: chapters[0].id))

        try bookRepo.deleteBook(id: book.id)
        XCTAssertTrue(try bookRepo.fetchChapters(bookId: book.id).isEmpty)
        XCTAssertNil(try bookRepo.fetchProgress(bookId: book.id))
    }

    func testImportLegadoJSONSources() throws {
        let db = try DatabaseManager.makeInMemory()
        let sourceRepo = SourceRepository(database: db)

        let json = """
        [
          {
            "bookSourceName": "示例书源",
            "bookSourceUrl": "https://example.com/",
            "bookSourceGroup": "测试",
            "searchUrl": "/search?q={{key}}&p={{page}}",
            "ruleSearch": {
              "bookList": ".book-item",
              "name": "h3@text",
              "bookUrl": "a@href"
            },
            "ruleContent": {
              "content": "#content@html"
            }
          }
        ]
        """
        let count = try sourceRepo.importLegadoJSON(json)
        XCTAssertEqual(count, 1)

        let all = try sourceRepo.fetchAllSources()
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].id, "https://example.com")
        XCTAssertEqual(all[0].decodedLegadoSource()?.ruleContent?.content, "#content@html")
    }

    func testPersistSourceTestResults() throws {
        let db = try DatabaseManager.makeInMemory()
        let sourceRepo = SourceRepository(database: db)

        let json = """
        [
          {
            "bookSourceName": "站点甲",
            "bookSourceUrl": "https://a.example.com/",
            "bookSourceGroup": "精品,发现"
          },
          {
            "bookSourceName": "站点乙",
            "bookSourceUrl": "https://b.example.com/"
          }
        ]
        """
        _ = try sourceRepo.importLegadoJSON(json)
        let now = Date().timeIntervalSince1970

        try sourceRepo.updateTestResults([
            .init(id: "https://a.example.com", status: .ok, latencyMs: 245, error: nil, testedAt: now),
            .init(id: "https://b.example.com", status: .failed, latencyMs: nil, error: "HTTP 403", testedAt: now)
        ])

        let fetchedA = try sourceRepo.fetchSource(id: "https://a.example.com")
        XCTAssertEqual(fetchedA?.persistedTestStatus, .ok)
        XCTAssertEqual(fetchedA?.lastTestMs, 245)
        XCTAssertNil(fetchedA?.lastTestError)
        XCTAssertEqual(fetchedA?.groupTags, ["精品", "发现"])

        let fetchedB = try sourceRepo.fetchSource(id: "https://b.example.com")
        XCTAssertEqual(fetchedB?.persistedTestStatus, .failed)
        XCTAssertEqual(fetchedB?.lastTestError, "HTTP 403")

        // Saving an edited record with cleared test fields resets persisted test status.
        var edited = try XCTUnwrap(fetchedB)
        edited.name = "站点乙（已修）"
        edited.lastTestStatus = nil
        edited.lastTestMs = nil
        edited.lastTestError = nil
        edited.lastTestedAt = nil
        try sourceRepo.saveEditedSource(edited, replacingOldId: edited.id)

        let refetchedB = try sourceRepo.fetchSource(id: "https://b.example.com")
        XCTAssertEqual(refetchedB?.name, "站点乙（已修）")
        XCTAssertNil(refetchedB?.persistedTestStatus)
        XCTAssertNil(refetchedB?.lastTestError)
    }

    func testImportLegadoDataCompatibilitySkip() throws {
        let db = try DatabaseManager.makeInMemory()
        let sourceRepo = SourceRepository(database: db)

        let json = """
        [
          {
            "bookSourceName": "正常源",
            "bookSourceUrl": "https://ok.example.com/",
            "searchUrl": "/search?q={{key}}",
            "ruleSearch": { "bookList": ".item", "name": "a@text", "bookUrl": "a@href" },
            "ruleToc": { "chapterList": "dd" },
            "ruleContent": { "content": "#body@html" }
          },
          {
            "bookSourceName": "Android反射源",
            "bookSourceUrl": "https://jvm.example.com/",
            "searchUrl": "@js:Packages.java.lang.System.currentTimeMillis()"
          }
        ]
        """

        let report = try sourceRepo.importLegadoData(Data(json.utf8), skipUnsupported: true)
        XCTAssertEqual(report.imported, 1)
        XCTAssertEqual(report.compatibleCount, 1)
        XCTAssertEqual(report.skippedUnsupported, 1)
        XCTAssertEqual(try sourceRepo.fetchAllSources().count, 1)
    }
}
