import BookFormatKit
import PDFKit
import UIKit
import XCTest
@testable import NovelReader

final class BackupAndLocalBookTests: XCTestCase {

    func testQingYueFullBackupAndRestoreRoundTrip() throws {
        let db1 = try DatabaseManager.makeInMemory()
        let bookRepo1 = BookRepository(database: db1)
        let sourceRepo1 = SourceRepository(database: db1)
        let backup1 = BackupService(bookRepo: bookRepo1, sourceRepo: sourceRepo1)

        let now = Date().timeIntervalSince1970
        let book = BookRecord(
            id: "bk-roundtrip",
            sourceId: "https://src.example.com",
            bookUrl: "https://src.example.com/book/1",
            tocUrl: "https://src.example.com/book/1/toc",
            title: "山海志",
            author: "清风",
            coverUrl: "https://src.example.com/cover.jpg",
            intro: "示例简介",
            inBookshelf: true,
            isPinned: true,
            totalChapters: 12,
            latestChapterTitle: "第十二章",
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        try bookRepo1.saveBook(book)
        try bookRepo1.saveProgress(ReadingProgressRecord(
            bookId: book.id,
            chapterId: "ch-5",
            chapterUrl: "https://src.example.com/book/1/5",
            chapterTitle: "第五章 山谷",
            charOffset: 420,
            chapterPercent: 0.35,
            updatedAt: now
        ))

        let sourceJSON = """
        [{"bookSourceName":"示例源","bookSourceUrl":"https://src.example.com","searchUrl":"/s?q={{key}}","ruleSearch":{"bookList":".item","name":"a@text","bookUrl":"a@href"}}]
        """
        _ = try sourceRepo1.importLegadoJSON(sourceJSON)
        try sourceRepo1.upsertReplaceRule(ReplaceRuleRecord(
            id: "rule-1",
            name: "测试替换",
            pattern: "广告",
            replacement: "",
            isRegex: false,
            scope: nil,
            enabled: true,
            orderIndex: 0
        ))

        let exportedData = try backup1.exportFullBackupData()

        // Restore into a completely fresh database
        let db2 = try DatabaseManager.makeInMemory()
        let bookRepo2 = BookRepository(database: db2)
        let sourceRepo2 = SourceRepository(database: db2)
        let backup2 = BackupService(bookRepo: bookRepo2, sourceRepo: sourceRepo2)

        let report = try backup2.importSmartData(exportedData)
        XCTAssertEqual(report.formatLabel, "轻阅完整备份")
        XCTAssertEqual(report.booksImported, 1)
        XCTAssertEqual(report.progressesImported, 1)
        XCTAssertEqual(report.sourcesImported, 1)
        XCTAssertEqual(report.replaceRulesImported, 1)
        XCTAssertTrue(report.settingsRestored)

        let restoredBook = try bookRepo2.fetchBook(id: "bk-roundtrip")
        XCTAssertEqual(restoredBook?.title, "山海志")
        XCTAssertEqual(restoredBook?.isPinned, true)

        let restoredProgress = try bookRepo2.fetchProgress(bookId: "bk-roundtrip")
        XCTAssertEqual(restoredProgress?.chapterTitle, "第五章 山谷")
        XCTAssertEqual(restoredProgress?.charOffset, 420)

        let restoredSources = try sourceRepo2.fetchAllSources()
        XCTAssertEqual(restoredSources.count, 1)
        XCTAssertEqual(restoredSources.first?.name, "示例源")
    }

    func testImportLegadoBookshelfJSON() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)
        let sourceRepo = SourceRepository(database: db)
        let service = BackupService(bookRepo: bookRepo, sourceRepo: sourceRepo)

        let legadoBookshelf = """
        [
          {
            "bookUrl": "https://book.example.com/100",
            "tocUrl": "https://book.example.com/100/toc",
            "origin": "https://book.example.com",
            "originName": "示例书源",
            "name": "青萍剑",
            "author": "佚名",
            "coverUrl": "https://book.example.com/c.jpg",
            "intro": "剑出青萍。",
            "latestChapterTitle": "第八十章 终局",
            "totalChapterNum": 80,
            "durChapterTitle": "第二十章 试剑",
            "durChapterPos": 318,
            "durChapterTime": 1735450000000
          },
          {
            "bookUrl": "/storage/emulated/0/Download/local.txt",
            "origin": "loc_book",
            "name": "安卓本地书"
          }
        ]
        """

        let report = try service.importSmartData(Data(legadoBookshelf.utf8))
        XCTAssertEqual(report.formatLabel, "Legado 书架")
        XCTAssertEqual(report.booksImported, 1)
        XCTAssertEqual(report.progressesImported, 1)

        let shelf = try bookRepo.fetchBookshelf()
        XCTAssertEqual(shelf.count, 1)
        XCTAssertEqual(shelf[0].book.title, "青萍剑")
        XCTAssertEqual(shelf[0].book.author, "佚名")
        XCTAssertEqual(shelf[0].progress?.chapterTitle, "第二十章 试剑")
        XCTAssertEqual(shelf[0].progress?.charOffset, 318)
    }

    func testWebDAVPropfindXMLParsing() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/QingYue/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/QingYue/QingYue-backup-20261229.json</D:href>
            <D:propstat>
              <D:prop>
                <D:displayname>QingYue-backup-20261229.json</D:displayname>
                <D:getcontentlength>24576</D:getcontentlength>
                <D:getlastmodified>Tue, 29 Dec 2026 12:00:00 GMT</D:getlastmodified>
              </D:prop>
            </D:propstat>
          </D:response>
        </D:multistatus>
        """
        let files = WebDAVClient.parsePropfindXML(Data(xml.utf8))
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].name, "QingYue-backup-20261229.json")
        XCTAssertEqual(files[0].size, 24576)
        XCTAssertNotNil(files[0].lastModified)
    }

    func testLocalTXTImportGB18030AndCacheProtection() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)

        let rawText = """
        第一章 青山初雪
        雪落无声，山间小路已被一层薄霜覆盖。
        陈默紧了紧衣领，踏上石阶。

        第二章 渡口逢故人
        江风微凉，渡口边停着一叶扁舟。
        老人抬头一笑，示意他上船。
        """
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        let gbData = try XCTUnwrap(rawText.data(using: gb18030))

        let localBook = try LocalBookImporter.importData(gbData, filename: "雪夜行.txt", bookRepo: bookRepo)
        XCTAssertEqual(localBook.sourceId, "local")
        XCTAssertEqual(localBook.title, "雪夜行")
        XCTAssertEqual(localBook.totalChapters, 2)

        let localChapters = try bookRepo.fetchChapters(bookId: localBook.id)
        XCTAssertEqual(localChapters.count, 2)
        XCTAssertEqual(localChapters[0].title, "第一章 青山初雪")
        let body1 = try bookRepo.loadChapterBody(chapterId: localChapters[0].id)
        XCTAssertTrue(body1?.contains("雪落无声") == true)

        // Add an online book with cached body, then run clearAllChapterCaches()
        let now = Date().timeIntervalSince1970
        let onlineBook = BookRecord(
            id: "online-1",
            sourceId: "https://online.example.com",
            bookUrl: "https://online.example.com/1",
            tocUrl: nil,
            title: "在线小说",
            author: nil,
            coverUrl: nil,
            intro: nil,
            inBookshelf: true,
            isPinned: false,
            totalChapters: 1,
            latestChapterTitle: "第1章",
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil
        )
        try bookRepo.saveBook(onlineBook)
        let onlineChapters = try bookRepo.upsertChapters(bookId: onlineBook.id, tocItems: [("第1章", "https://online.example.com/1/1")])
        try bookRepo.saveChapterBody(chapterId: onlineChapters[0].id, text: "在线章节缓存正文内容。")

        let freed = try bookRepo.clearAllChapterCaches()
        XCTAssertGreaterThan(freed, 0)
        // Online book cache must be cleared...
        XCTAssertNil(try bookRepo.loadChapterBody(chapterId: onlineChapters[0].id))
        // ...while imported local TXT book body MUST remain intact!
        let survivedLocalBody = try bookRepo.loadChapterBody(chapterId: localChapters[0].id)
        XCTAssertTrue(survivedLocalBody?.contains("雪落无声") == true)
    }

    func testLocalEPUBImportFromMinimalZip() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)

        let containerXML = """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opfXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>长安雨记</dc:title>
            <dc:creator>林深</dc:creator>
            <dc:description>一部用于验证本地 EPUB 解析的短篇示例。</dc:description>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="text/ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """
        let ncxXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">
          <navMap>
            <navPoint id="np1"><navLabel><text>第一回 暮雨长安</text></navLabel><content src="text/ch1.xhtml"/></navPoint>
            <navPoint id="np2"><navLabel><text>第二回 曲江夜话</text></navLabel><content src="text/ch2.xhtml"/></navPoint>
          </navMap>
        </ncx>
        """
        let ch1HTML = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body><h1>第一回 暮雨长安</h1><p>春雨细如牛毛，落满朱雀大街的青砖瓦檐，远处传来阵阵钟声。</p><p>茶楼二层凭栏处，一人正执卷静读。</p></body></html>
        """
        let ch2HTML = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body><h1>第二回 曲江夜话</h1><p>夜色渐深，曲江池畔灯影摇曳，画舫轻荡在微澜之中。</p><p>故人重逢，一壶浊酒话尽十年风云。</p></body></html>
        """

        let epubData = MinimalZipArchive.buildStoreArchive(entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/content.opf", Data(opfXML.utf8)),
            ("OEBPS/toc.ncx", Data(ncxXML.utf8)),
            ("OEBPS/text/ch1.xhtml", Data(ch1HTML.utf8)),
            ("OEBPS/text/ch2.xhtml", Data(ch2HTML.utf8))
        ])

        let book = try LocalBookImporter.importData(epubData, filename: "fallback.epub", bookRepo: bookRepo)
        XCTAssertEqual(book.sourceId, "local")
        XCTAssertEqual(book.title, "长安雨记")
        XCTAssertEqual(book.author, "林深")
        XCTAssertEqual(book.totalChapters, 2)

        let chapters = try bookRepo.fetchChapters(bookId: book.id)
        XCTAssertEqual(chapters.map(\.title), ["第一回 暮雨长安", "第二回 曲江夜话"])
        let body2 = try bookRepo.loadChapterBody(chapterId: chapters[1].id)
        XCTAssertTrue(body2?.contains("曲江池畔灯影摇曳") == true)
    }

    func testLocalPDFImportAndAssetCleanup() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)

        let pageRect = CGRect(x: 0, y: 0, width: 320, height: 480)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let pdfData = renderer.pdfData { ctx in
            ctx.beginPage()
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 16)]
            ("第一页 测试正文内容" as NSString).draw(at: CGPoint(x: 24, y: 40), withAttributes: attrs)
            ctx.beginPage()
            ("第二页 后续段落" as NSString).draw(at: CGPoint(x: 24, y: 40), withAttributes: attrs)
        }

        let book = try LocalBookImporter.importData(pdfData, filename: "PDF样书.pdf", bookRepo: bookRepo)
        defer { LocalBookImporter.deleteLocalAssets(for: book) }

        XCTAssertTrue(book.isLocalPDF)
        XCTAssertEqual(book.sourceId, "local")
        XCTAssertEqual(book.title, "PDF样书")
        XCTAssertEqual(book.totalChapters, 2)
        XCTAssertEqual(book.latestChapterTitle, "共 2 页")

        let fileURL = try XCTUnwrap(book.localPDFFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let reopened = try XCTUnwrap(PDFDocument(url: fileURL))
        XCTAssertEqual(reopened.pageCount, 2)
        XCTAssertTrue(reopened.page(at: 0)?.string?.contains("第一页") == true)
        XCTAssertNotNil(book.coverUrl)
    }

    func testLocalCBZImportNaturalOrderAndCleanup() throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60))
        let png1 = renderer.pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        let png2 = renderer.pngData { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        let comicInfo = """
        <ComicInfo><Title>晴空漫画</Title><Writer>画师甲</Writer><Manga>Yes</Manga></ComicInfo>
        """
        let cbzData = MinimalZipArchive.buildStoreArchive(entries: [
            ("ComicInfo.xml", Data(comicInfo.utf8)),
            ("p10.png", png2),
            ("p2.png", png1)
        ])

        let book = try LocalBookImporter.importData(cbzData, filename: "comic.cbz", bookRepo: bookRepo)
        defer { LocalBookImporter.deleteLocalAssets(for: book) }

        XCTAssertTrue(book.isLocalCBZ)
        XCTAssertTrue(book.isFixedPageLocalBook)
        XCTAssertEqual(book.title, "晴空漫画")
        XCTAssertEqual(book.author, "画师甲")
        XCTAssertEqual(book.totalChapters, 2)
        XCTAssertEqual(book.latestChapterTitle, "共 2 页")

        let fileURL = try XCTUnwrap(book.localCBZFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let reader = try CBZArchiveReader(fileURL: fileURL)
        XCTAssertEqual(reader.pageEntries.map(\.path), ["p2.png", "p10.png"])
        XCTAssertTrue(reader.comicInfo?.isMangaRightToLeft == true)
    }

    func testIncomingFileURLHandlesBookAndJSON() async throws {
        let db = try DatabaseManager.makeInMemory()
        let bookRepo = BookRepository(database: db)
        let sourceRepo = SourceRepository(database: db)
        let backupService = BackupService(bookRepo: bookRepo, sourceRepo: sourceRepo)

        // 1. Incoming TXT file via Open-In
        let txtURL = FileManager.default.temporaryDirectory.appendingPathComponent("跨应用测试书.txt")
        let txtContent = "第一章 初见\n微风拂过青石板路。\n\n第二章 远行\n夕阳西下，孤帆远影。"
        try Data(txtContent.utf8).write(to: txtURL)
        defer { try? FileManager.default.removeItem(at: txtURL) }

        let bookOutcome = await IncomingURLHandler.handle(url: txtURL, bookRepo: bookRepo, backupService: backupService)
        if case .importedBook(let book) = bookOutcome {
            XCTAssertEqual(book.title, "跨应用测试书")
            XCTAssertEqual(book.totalChapters, 2)
        } else {
            XCTFail("Expected .importedBook outcome")
        }

        // 2. Incoming Legado bookSource JSON via Open-In
        let jsonURL = FileManager.default.temporaryDirectory.appendingPathComponent("shared-sources.json")
        let sourceJSON = """
        [{"bookSourceName":"跨应用分享源","bookSourceUrl":"https://shared.example.com","searchUrl":"/s?q={{key}}","ruleSearch":{"bookList":".item","name":"a@text","bookUrl":"a@href"}}]
        """
        try Data(sourceJSON.utf8).write(to: jsonURL)
        defer { try? FileManager.default.removeItem(at: jsonURL) }

        let jsonOutcome = await IncomingURLHandler.handle(url: jsonURL, bookRepo: bookRepo, backupService: backupService)
        if case .importedBackup(let report) = jsonOutcome {
            XCTAssertEqual(report.formatLabel, "Legado 书源")
            XCTAssertEqual(report.sourcesImported, 1)
        } else {
            XCTFail("Expected .importedBackup outcome")
        }

        // 3. Incoming exploded (unzipped) .epub directory bundle (as shared by Apple Books)
        let epubDir = FileManager.default.temporaryDirectory.appendingPathComponent("BooksShared.epub", isDirectory: true)
        let metaInf = epubDir.appendingPathComponent("META-INF", isDirectory: true)
        let oebps = epubDir.appendingPathComponent("OEBPS", isDirectory: true)
        try FileManager.default.createDirectory(at: metaInf, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oebps, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: epubDir) }

        try Data("""
        <?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """.utf8).write(to: metaInf.appendingPathComponent("container.xml"))
        try Data("""
        <?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/opf" version="2.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>图书分享样书</dc:title><dc:creator>测试作者</dc:creator></metadata><manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="c1"/></spine></package>
        """.utf8).write(to: oebps.appendingPathComponent("content.opf"))
        try Data("""
        <html><body><h1>第一章 启程</h1><p>这是从 Apple Books 分享出来的解包 EPUB 目录测试正文内容，用于验证跨应用导入。</p></body></html>
        """.utf8).write(to: oebps.appendingPathComponent("c1.xhtml"))

        let dirOutcome = await IncomingURLHandler.handle(url: epubDir, bookRepo: bookRepo, backupService: backupService)
        if case .importedBook(let book) = dirOutcome {
            XCTAssertEqual(book.title, "图书分享样书")
            XCTAssertEqual(book.author, "测试作者")
            XCTAssertEqual(book.totalChapters, 1)
        } else {
            XCTFail("Expected .importedBook outcome for exploded .epub directory")
        }
    }
}
