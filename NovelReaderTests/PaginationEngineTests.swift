import XCTest
@testable import NovelReader

final class PaginationEngineTests: XCTestCase {
    func testPaginationCoversEntireTextWithoutGapsOrOverlaps() {
        let body = (1...25).map { idx in
            "第\(idx)段：秋风掠过长街，灯火映照在青石板路上。这是一段用于检验 CoreText 精确分页切分逻辑的长文本段落，确保每一页无缝衔接且不会丢失任何字符。"
        }.joined(separator: "\n\n")

        var config = TypographyConfig()
        config.fontSize = 18
        config.lineSpacing = 10
        config.enableT2S = false

        let viewport = CGSize(width: 390, height: 844)
        let layout = PaginationEngine.paginate(
            chapterId: "ch-1",
            title: "第一章 长街夜行",
            body: body,
            viewportSize: viewport,
            config: config
        )

        XCTAssertGreaterThan(layout.pageCount, 2)

        var expectedLocation = 0
        for (idx, slice) in layout.pages.enumerated() {
            XCTAssertEqual(slice.pageIndex, idx)
            XCTAssertEqual(slice.range.location, expectedLocation, "Gap or overlap detected at page \(idx)")
            XCTAssertGreaterThan(slice.range.length, 0)
            expectedLocation = NSMaxRange(slice.range)
        }
        XCTAssertEqual(expectedLocation, layout.attributedText.length)
    }

    func testCharOffsetAnchorPreservedAcrossFontSizeChanges() {
        let body = (1...20).map { idx in
            "第\(idx)段：这是用来验证当读者把字号从较小调大之后，阅读器能否依然精准停留在同一句话上的测试段落。"
        }.joined(separator: "\n\n")

        let viewport = CGSize(width: 390, height: 844)
        var smallConfig = TypographyConfig()
        smallConfig.fontSize = 16
        smallConfig.enableT2S = false
        let smallLayout = PaginationEngine.paginate(
            chapterId: "ch-1",
            title: "第一章",
            body: body,
            viewportSize: viewport,
            config: smallConfig
        )

        let targetOffset = smallLayout.charOffset(forPageIndex: min(1, smallLayout.pageCount - 1))

        var largeConfig = smallConfig
        largeConfig.fontSize = 24
        let largeLayout = PaginationEngine.paginate(
            chapterId: "ch-1",
            title: "第一章",
            body: body,
            viewportSize: viewport,
            config: largeConfig
        )

        XCTAssertGreaterThan(largeLayout.pageCount, smallLayout.pageCount)
        let restoredPage = largeLayout.pageIndex(forCharOffset: targetOffset)
        let restoredRange = largeLayout.pages[restoredPage].range
        XCTAssertTrue(NSLocationInRange(targetOffset, restoredRange))
    }
}
