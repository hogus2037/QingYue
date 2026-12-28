import XCTest
@testable import NovelReader

final class LegadoRuleEngineTests: XCTestCase {
    func testJsoupShorthandAndCombinators() throws {
        let html = """
        <html><body>
          <div class="list">
            <div class="item"><a href="/book/1">第一本书</a><span class="author">作者A（连载）</span></div>
            <div class="item"><a href="/book/2">第二本书</a><span class="author">作者B</span></div>
          </div>
          <div id="content"><p>正文第一段</p><p>正文第二段</p></div>
          <div class="nav"><a href="/txt/1/10">上一章</a><a href="/txt/1/12">下一章</a></div>
        </body></html>
        """

        let items = try LegadoRuleEngine.evalElements(rule: "class.item", content: html, baseUrl: "https://example.com")
        XCTAssertEqual(items.count, 2)

        let firstTitle = try LegadoRuleEngine.evalElementString(rule: "tag.a.0@text", htmlSnippet: items[0], baseUrl: "https://example.com")
        XCTAssertEqual(firstTitle, "第一本书")

        let firstUrl = try LegadoRuleEngine.evalElementString(rule: "tag.a.0@href", htmlSnippet: items[0], baseUrl: "https://example.com")
        XCTAssertEqual(firstUrl, "https://example.com/book/1")

        let cleanedAuthor = try LegadoRuleEngine.evalElementString(
            rule: "class.author@text##（连载）##",
            htmlSnippet: items[0],
            baseUrl: "https://example.com"
        )
        XCTAssertEqual(cleanedAuthor, "作者A")

        let nextLink = try LegadoRuleEngine.evalString(
            rule: ".missing@href||.nav a.-1@href",
            content: html,
            baseUrl: "https://example.com"
        )
        XCTAssertEqual(nextLink, "https://example.com/txt/1/12")
    }

    func testJSONPathAndRequestSpec() throws {
        let json = """
        {
          "data": {
            "books": [
              { "title": "雪中悍刀行", "url": "/b/101" },
              { "title": "庆余年", "url": "/b/102" }
            ]
          }
        }
        """

        let list = try LegadoRuleEngine.evalElements(rule: "$.data.books[*]", content: json, baseUrl: "https://api.example.com")
        XCTAssertEqual(list.count, 2)
        let title = try LegadoRuleEngine.evalElementString(rule: "$.title", htmlSnippet: list[0], baseUrl: "https://api.example.com")
        XCTAssertEqual(title, "雪中悍刀行")

        let spec = LegadoRequestSpec.parse(
            template: #"/search,{"method":"POST","body":"kw={{key}}&p={{page}}","webView":true}"#,
            baseUrl: "https://example.com",
            key: "剑来",
            page: 2
        )
        XCTAssertEqual(spec.url, "https://example.com/search")
        XCTAssertEqual(spec.method, "POST")
        XCTAssertTrue(spec.webView)
        XCTAssertTrue(spec.body?.contains("p=2") == true)
    }

    func testJavaScriptCoreShimAndUnsupportedJavaReflection() throws {
        let html = "<div id='id'>abc</div>"
        let hashed = try LegadoRuleEngine.evalString(
            rule: "#id@text@js:result.toUpperCase() + '_' + java.md5Encode(result).slice(0, 6)",
            content: html,
            baseUrl: "https://example.com"
        )
        XCTAssertEqual(hashed, "ABC_900150")

        XCTAssertThrowsError(
            try LegadoRuleEngine.evalString(
                rule: "#id@text@js:Packages.javax.crypto.Cipher.getInstance('AES')",
                content: html,
                baseUrl: "https://example.com"
            )
        )
    }
}
