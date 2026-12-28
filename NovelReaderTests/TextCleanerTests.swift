import XCTest
@testable import NovelReader

final class TextCleanerTests: XCTestCase {
    func testHTMLExtractionAndReplaceRules() {
        let html = """
        <div id="txtcontent0">
            <script>alert('ad')</script>
            <p>　　第一段內容。</p>
            <div class="ad">我是广告</div>
            <p>第二段內容。<br>第三段內容。</p>
            <p>本章未完，请点击下一页继续阅读</p>
        </div>
        """

        let extracted = TextCleaner.extractParagraphsFromHTML(html)
        XCTAssertFalse(extracted.contains("alert"))
        XCTAssertFalse(extracted.contains("我是广告"))

        let rule = ReplaceRuleRecord(
            id: "r1",
            name: "去翻页提示",
            pattern: #"(?m)^.*本章未完.*$"#,
            replacement: "",
            isRegex: true,
            scope: nil,
            enabled: true,
            orderIndex: 0
        )

        let cleaned = TextCleaner.clean(extracted, rules: [rule])
        XCTAssertFalse(cleaned.contains("本章未完"))
        XCTAssertTrue(cleaned.contains("第一段內容。"))
        XCTAssertTrue(cleaned.contains("第三段內容。"))

        let simplified = TextCleaner.convertTraditionalToSimplified("輕閱 繁體字轉換測試")
        XCTAssertEqual(simplified, "轻阅 繁体字转换测试")
    }
}
