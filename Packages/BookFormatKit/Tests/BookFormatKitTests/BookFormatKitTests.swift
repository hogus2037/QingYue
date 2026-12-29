import BookFormatKit
import CoreGraphics
import Foundation
import XCTest

final class BookFormatKitTests: XCTestCase {

    func testTXTGB18030AndCustomChapterRule() throws {
        let text = """
        === 001 序幕 ===
        风起青萍之末，夜色渐浓。

        === 002 启程 ===
        晨光微亮，少年背起行囊踏上山路。
        """
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        let data = try XCTUnwrap(text.data(using: gb18030))

        let options = BookFormatParseOptions(txtChapterRulePatterns: [#"^===\s*\d+.*===$"#])
        let doc = try BookFormatRegistry.shared.parse(data: data, filename: "山路行.txt", options: options)

        XCTAssertEqual(doc.format, .txt)
        XCTAssertEqual(doc.renderMode, .reflowable)
        XCTAssertEqual(doc.title, "山路行")
        XCTAssertEqual(doc.chapters.count, 2)
        XCTAssertEqual(doc.chapters[0].title, "=== 001 序幕 ===")
        XCTAssertTrue(doc.chapters[1].plainText.contains("晨光微亮"))
    }

    func testEPUBStructuredBlocksAndInlineImageResource() throws {
        let containerXML = """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """
        let opfXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>插画测试集</dc:title>
            <dc:creator>林深</dc:creator>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="img1" href="images/scene.png" media-type="image/png"/>
          </manifest>
          <spine toc="ncx"><itemref idref="ch1"/></spine>
        </package>
        """
        let ncxXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">
          <navMap>
            <navPoint id="np1"><navLabel><text>第一回 烟雨楼</text></navLabel><content src="text/ch1.xhtml"/></navPoint>
          </navMap>
        </ncx>
        """
        let ch1HTML = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <h1>第一回 烟雨楼</h1>
          <p>细雨斜织，石阶泛起微光，茶肆里飘出淡淡清香。</p>
          <img src="../images/scene.png" alt="烟雨楼远景" />
          <blockquote>一蓑烟雨任平生。</blockquote>
        </body></html>
        """
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let epubData = MinimalZipArchive.buildStoreArchive(entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/content.opf", Data(opfXML.utf8)),
            ("OEBPS/toc.ncx", Data(ncxXML.utf8)),
            ("OEBPS/text/ch1.xhtml", Data(ch1HTML.utf8)),
            ("OEBPS/images/scene.png", fakePNG)
        ])

        let doc = try BookFormatRegistry.shared.parse(data: epubData, filename: "sample.epub")
        XCTAssertEqual(doc.format, .epub)
        XCTAssertEqual(doc.title, "插画测试集")
        XCTAssertEqual(doc.author, "林深")
        XCTAssertEqual(doc.chapters.count, 1)
        XCTAssertEqual(doc.chapters[0].title, "第一回 烟雨楼")
        XCTAssertTrue(doc.chapters[0].blocks.contains(.image(resourcePath: "OEBPS/images/scene.png", caption: "烟雨楼远景")))
        XCTAssertTrue(doc.chapters[0].blocks.contains(.quote("一蓑烟雨任平生。")))
        XCTAssertEqual(doc.resources["OEBPS/images/scene.png"]?.data, fakePNG)
    }

    func testPDFParsingCrossPlatformAndThumbnail() throws {
        let pdfData = makeSamplePDFData(pageCount: 2)
        let doc = try BookFormatRegistry.shared.parse(data: pdfData, filename: "样书.pdf")

        XCTAssertEqual(doc.format, .pdf)
        XCTAssertEqual(doc.renderMode, .fixedPage)
        XCTAssertEqual(doc.title, "样书")
        XCTAssertEqual(doc.pageCount, 2)
        XCTAssertNotNil(doc.coverData)
        XCTAssertEqual(doc.coverExtension, "jpg")
    }

    func testCBZNaturalSortingAndComicInfoMetadata() throws {
        let comicInfoXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <ComicInfo>
          <Series>海风物语</Series>
          <Number>1</Number>
          <Writer>青岚</Writer>
          <Summary>测试用 CBZ 漫画。</Summary>
          <Manga>YesAndRightToLeft</Manga>
        </ComicInfo>
        """
        let img1 = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        let img2 = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let img10 = Data([0x89, 0x50, 0x4E, 0x47, 0x0A])

        let cbzData = MinimalZipArchive.buildStoreArchive(entries: [
            ("__MACOSX/._page_1.png", Data([0x00])),
            ("ComicInfo.xml", Data(comicInfoXML.utf8)),
            ("page_10.png", img10),
            ("page_2.png", img2),
            ("page_1.png", img1)
        ])

        let doc = try BookFormatRegistry.shared.parse(data: cbzData, filename: "fallback.cbz")
        XCTAssertEqual(doc.format, .cbz)
        XCTAssertEqual(doc.renderMode, .fixedPage)
        XCTAssertEqual(doc.title, "海风物语 #1")
        XCTAssertEqual(doc.author, "青岚")
        XCTAssertEqual(doc.pageCount, 3)
        XCTAssertTrue(doc.isRightToLeft)
        XCTAssertEqual(doc.coverData, img1)

        let reader = try CBZArchiveReader(data: cbzData)
        XCTAssertEqual(reader.pageEntries.map(\.path), ["page_1.png", "page_2.png", "page_10.png"])
        XCTAssertEqual(try reader.imageData(at: 2), img10)
    }

    private func makeSamplePDFData(pageCount: Int) -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 420)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }
        for _ in 0..<pageCount {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
            ctx.fill(mediaBox)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }
}
