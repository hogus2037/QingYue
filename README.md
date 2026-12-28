<p align="center">
  <img src="docs/icon.png" width="120" height="120" alt="QingYue App Icon" />
</p>

<h1 align="center">QingYue（轻阅）</h1>

<p align="center">
  一款原生 iOS SwiftUI + CoreText 真分页阅读器，支持 Legado 3.0 书源规则与内置网页正文提取。<br/>
  A native iOS reader built with SwiftUI, CoreText real pagination, GRDB, and Legado 3.0 rule compatibility.
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/platform-iOS%2017%2B-blue" />
  <img alt="Swift" src="https://img.shields.io/badge/Swift-5.9%2B-orange" />
  <img alt="License" src="https://img.shields.io/badge/License-GPL--3.0-green" />
</p>

> [!IMPORTANT]
> **免责声明 / Disclaimer**
>
> QingYue（轻阅）是一款开源的纯本地文本排版与自定义规则解析工具，**不内置、不提供、不存储任何书源、书籍或受版权保护的内容**。所有书源与网页内容均由用户自行导入和访问，请遵守当地法律法规及目标站点条款，支持正版阅读。

---

## 核心特性 / Features

- **CoreText 原生真分页阅读器**
  - 按精确 UTF-16 字符偏移量（`char_offset`）分页与锚定，调整字号、行距、段距、边距或切换字体时阅读位置不漂移。
  - 三章节滑动预渲染窗口 + 预建 `CTFrame` 缓存，支持左右平移、仿真/滚动翻页、自动翻页与无闪烁跨章衔接。
  - 4 套阅读主题（护眼纸张、羊皮纸、深灰夜间、OLED 纯黑）、系统 ICU 实时繁转简（不污染本地原始缓存）。
- **Legado 3.0 书源兼容（基于 [`LegadoKit`](https://github.com/hogus2037/LegadoKit)）**
  - 支持单条或大型数组 Legado JSON 书源（订阅链接 / 粘贴文本）容错导入。
  - 可视化表单 + 原始 JSON 双模式书源编辑器，支持编辑页内边改边测。
  - 书源多维度筛选（启用/禁用/WebView/HTTP/分组/测试可用/失效）、16 路并发批量测源、多选批量启用/禁用/删除与一键清理失效源。
  - 跨书源流式聚合搜索、阅读器内在线测速换源（保留阅读进度）、书架同名书去重提示。
- **正文净化与目录管理**
  - 支持书源级 `replaceRegex` 与全局/按作用范围（`scope`）的自定义净化替换规则，内置正则实时语法校验、测试预览及 Legado 替换规则 JSON 导入导出。
  - 完整目录搜索、倒序、左滑单删、长按区间删除及多选批量删除。
  - 书架追更检查、封面红色 `+N` 更新角标、未读章数 / 已读完提示。
- **内置阅读浏览器**
  - `WKWebView` 与后台提取共享 Cookie 会话；遇到网站人机验证时切换至可见页面由用户手动完成，通过后自动返回继续阅读。
- **本地存储**
  - 基于 [GRDB.swift](https://github.com/groue/GRDB.swift)（WAL 模式）+ Apple 原生 LZFSE 章节正文压缩，缓存占用小且支持离线阅读。

---

## 非目标 / Non-Goals

为保持项目边界清晰，本项目**明确不做**：
- 不内置任何第三方小说站书源或提供书源订阅源；
- 不提供自动绕过 / 自动破解人机验证（CAPTCHA / Turnstile）的脚本或钩子；
- 不内置任何云端书库或侵权内容分发服务。

---

## 项目结构 / Architecture

```text
QingYue/
├── Config/
│   ├── Signing.xcconfig           # 默认开源签名配置（不含个人 Team ID）
│   └── Local.xcconfig.example     # 本地真机签名配置模板
├── NovelReader/
│   ├── App/                       # App 入口、Tab 导航、依赖注入容器
│   ├── Core/
│   │   ├── Database/              # GRDB 6 表模型、LZFSE 压缩、仓储层
│   │   ├── Extraction/            # HTTP/WebView 执行器、正文清洗、LegadoKit 宿主桥接
│   │   ├── Pagination/            # CoreText 真分页引擎、排版主题配置
│   │   └── Preload/               # 串行限速预加载调度器
│   └── Features/
│       ├── Bookshelf/             # 书架（列表/宫格、追更角标、未读统计）
│       ├── Browser/               # 共享会话内置浏览器与原生阅读提取
│       ├── Reader/                # CoreText 阅读器、HUD、目录管理、换源
│       └── Sources/               # 书源筛选/测试/编辑、跨源搜书、替换规则
└── NovelReaderTests/              # 数据库、分页、正文清洗与规则引擎单元测试
```

底层 Legado 规则解析与 JS 运行时已抽离为独立 MIT 开源 SwiftPM 包：**[LegadoKit](https://github.com/hogus2037/LegadoKit)**（含零依赖的 `LegadoJSKit` 与基于 `SwiftSoup` 的 `LegadoKit`）。

---

## 构建与运行 / Build & Run

1. 环境要求：**Xcode 16+**，**iOS 17.0+**。
2. 克隆仓库并用 Xcode 打开 `NovelReader.xcodeproj`：
   ```bash
   git clone https://github.com/hogus2037/QingYue.git
   cd QingYue
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   ```
3. 在 `Config/Local.xcconfig` 中填入你的 Apple Developer Team ID 与自定义 Bundle ID（该文件已写入 `.gitignore`，不会提交到 Git）。
4. 在 Xcode 中选择真机或模拟器运行，或执行单元测试：
   ```bash
   xcodebuild test -project NovelReader.xcodeproj -scheme NovelReader \
     -destination 'platform=iOS Simulator,name=iPhone 16'
   ```

---

## 开源协议 / License

本项目采用 **[GNU General Public License v3.0](LICENSE)** 协议开源。
