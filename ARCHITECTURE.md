# NovelReader 架构设计文档（v1）

## 1. 目标与边界

- **定位**：iPhone 自用原生小说阅读器，解决 PWA 排版差、长文无真分页、Cloudflare 人机验证阻断纯爬虫的痛点。
- **双入口统一管道**：
  1. **内置浏览器（`WKWebView`）**：浏览任意网页小说/文章站点，遇到人机验证时手动通过后一键切入原生真分页阅读器。
  2. **Legado（阅读 3.0）书源兼容**：导入标准 Legado JSON 书源，统一走 `HTTPExecutor` / `WebViewExecutor` + `LegadoRuleEngine`。
- **一期不做**：听书（TTS）、CloudKit 实时同步（数据库已预留 `updated_at` / `deleted_at` 字段）、发现瀑布流、漫画/音频源、Android `Packages.*` Java 反射脚本。

## 2. 四层架构

1. **表现层（SwiftUI + UIKit 桥接）**
   - `BookshelfView` / `BrowserShellView` / `SourcesView` / `SearchBooksView`：纯 SwiftUI。
   - `ReaderContainerView` + `CoreTextPageView`：使用 `UIPageViewController` + `CoreText` 绘制视图，保证超长章节 120Hz 翻页与零切行。
2. **核心引擎层**
   - `PaginationEngine`：`CTFramesetter` 纯内存分页，输出 `[PageSlice]`（UTF-16 `NSRange`），按字符偏移锚定位置，调字号/行距永不漂移。
   - `LegadoRuleEngine`：基于 `SwiftSoup`（Jsoup/CSS 语法）、轻量 JSONPath、正则净化与组合器（`&&` / `||` / `%%`）、URL 模板与参数、`JavaScriptCore` 基础 `@js:` 垫片。
   - `TextCleaner`：`replace_rules` 净化替换 + 段落归一化 + 系统 ICU 繁转简（`Hant-Hans`）。
   - `PreloadScheduler`：单队列串行限流预加载（默认 ≥1500ms 间隔，预抓后 2 章），命中 CF 盾立即挂起并唤起可见 WebView。
3. **Web 会话层**
   - `WebSessionManager`：前台浏览/过盾 WebView 与后台提取 WebView 共享 `WKWebsiteDataStore.default()`，确保 `cf_clearance` 与登录 Cookie 全 App 互通。
4. **数据层（GRDB / SQLite WAL）**
   - 目录与正文分离存储，正文使用系统原生 `LZFSE` 压缩。

## 3. 数据库 Schema（6 张表）

| 表名 | 职责 | 关键设计 |
| :--- | :--- | :--- |
| `book_sources` | 书源与浏览器站点规则 | 存完整 `raw_json` 零丢失；支持 `prefer_webview`、`min_request_interval_ms`、`chapter_url_regex` |
| `books` | 书架与书籍元数据 | 关联 `source_id`，支持置顶、浏览历史与书架分离、预留 `deleted_at` |
| `chapters` | 轻量章节目录索引 | 不含正文；同时维护 `order_index` 与 `prev_url`/`next_url` 双轨链表 |
| `chapter_bodies` | 独立正文内容表 | 按 `chapter_id` 主键懒加载，`LZFSE` 压缩，记录 `byte_size` 便于缓存清理 |
| `reading_progress` | 独立阅读进度表 | 以 `char_offset`（UTF-16 字符偏移）定位，跨字号/屏幕无损还原 |
| `replace_rules` | 正文净化替换规则 | 兼容 Legado 净化规则，支持按全局/站点/书名作用域过滤 |

## 4. 最小依赖

- `GRDB.swift`（SQLite WAL）
- `SwiftSoup`（HTML DOM / CSS 选择器）
- 其余全部使用苹果系统框架：`SwiftUI`、`UIKit`、`CoreText`、`WebKit`、`JavaScriptCore`、`Compression`、`Foundation`。
