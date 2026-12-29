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
  <a href="https://github.com/hogus2037/QingYue/actions/workflows/ci.yml">
    <img alt="iOS CI" src="https://github.com/hogus2037/QingYue/actions/workflows/ci.yml/badge.svg" />
  </a>
  <a href="https://github.com/hogus2037/QingYue/releases">
    <img alt="Release" src="https://img.shields.io/github/v/release/hogus2037/QingYue" />
  </a>
</p>

> [!IMPORTANT]
> **免责声明 / Disclaimer**
>
> QingYue（轻阅）是一款开源的纯本地文本排版与自定义规则解析工具，**不内置、不提供、不存储任何书源、书籍或受版权保护的内容**。所有书源与网页内容均由用户自行导入和访问，请遵守当地法律法规及目标站点条款，支持正版阅读。

---

## 核心特性 / Features

- **CoreText 原生真分页阅读器**
  - 按精确 UTF-16 字符偏移量（`char_offset`）分页与锚定，调整字号、行距、段距、边距或切换字体时阅读位置不漂移。
  - 三章节滑动预渲染窗口 + 预建 `CTFrame` 缓存，支持左右平移、仿真翻页、上下滚动（懒加载 + 阅读百分比 + 三区点击翻页）与自动翻页。
  - 5 套阅读主题（素白、暖纸、牛皮、护眼、夜间），**App 全局深浅色自动跟随当前阅读背景**；内置系统 ICU 实时繁转简（不污染本地原始缓存）。
  - 支持先试读后按需加入书架、阅读页内在线测速换源（保留当前阅读进度）、完整目录搜索/倒序/单删/区间删除与批量删除。
- **Legado 3.0 书源管理（基于独立包 [`LegadoKit`](https://github.com/hogus2037/LegadoKit)）**
  - 苹果备忘录/邮件式**两级导航**：一级页清晰汇总「状态（全部 / 已启用 / 可用 / 需验证 / 失效 / 已禁用）」「分组」与「工具」，下拉即全局搜索书源；二级页为纯净列表，支持排序、通道筛选（HTTP / WebView）、多选与失效源一键清理。
  - 容错导入 Legado JSON 书源（订阅链接、本地 `.json` 文件、剪贴板自动预填或文本粘贴），配备可视化表单 + 原始 JSON 双模式编辑器。
  - 低功耗批量测源（限并发、单源硬超时、退后台自动停止），测试状态、延迟与错误原因持久化到 SQLite，重启不丢失。
  - 导入前静态兼容性预检、跨书源流式聚合搜索（书架下拉搜索回车直达）、搜索历史与多维排序。
  - 支持书源发现书库（`exploreUrl` / `ruleExplore` 分类与分页浏览）及 `loginUrl` 交互式 WebView 登录（共享 Cookie 会话）。
- **书架、本地阅读与追更**
  - 支持本地 **TXT（UTF-8 / GB18030 / UTF-16 自动编码识别 + 智能中英文章节切分）**、**EPUB（零三方依赖解析封面、OPF、NCX/Nav 目录与正文）**、**PDF（原生 PDFKit 矢量渲染、大纲目录、全文搜索、夜间反色与纯文字重排）** 与 **CBZ（漫画压缩包，自然排页、`ComicInfo.xml`、左开/日漫右开/条漫竖滑）** 导入阅读。
  - **系统跨 App 分享接入**：已注册 `CFBundleDocumentTypes` 与 `qingyue://import?url=...` Deep Link，支持从微信、Telegram、文件、Safari、隔空投送等直接分享 `.txt` / `.epub` / `.pdf` / `.cbz` / `.json`（书源、净化规则或备份）到轻阅一键导入或直达阅读，并支持将备份与本地原文件反向分享到其他 App。
  - 列表 / 三列宫格视图切换、缺封面自动生成排版封面、下拉搜索与下拉追更、同名书去重提示、红色 `+N` 更新角标。
  - 追更遇到需人机验证站点时**即时提示**并按域名去重，过盾后自动批量重刷该站点全部受影响书籍。
- **正文净化与内置阅读浏览器**
  - 支持书源级 `replaceRegex` 与全局/按作用范围（`scope`）的自定义净化替换规则，内置正则实时语法校验、预览及 Legado 规则 JSON 导入导出。
  - `WKWebView` 与后台提取共享 `WKWebsiteDataStore` 会话、对齐当前 iOS 版本的真实 Safari UA；隐藏 WebView 空闲自动清空并在后台释放，降低能耗与发热。
- **全量备份恢复（本地 / WebDAV）与存储**
  - 「我的」Tab 提供**本地 JSON 全量导出/恢复**与 **WebDAV 云同步**（支持坚果云 / Nextcloud / Alist，密码存放在系统钥匙串），涵盖书架、阅读进度、书源、净化规则与排版设置，并兼容导入 Android Legado 的 `bookshelf.json`、`bookSource.json`、`replaceRule.json`。
  - 提供在线章节/封面缓存统计与分项清理（自动保护导入的本地 TXT / EPUB 书籍不被误删）。
  - 基于 [GRDB.swift](https://github.com/groue/GRDB.swift)（SQLite WAL 模式）+ Apple 原生 LZFSE 章节正文压缩，缓存占用小且支持离线阅读。

---

## 安装与运行 / Installation

### 方式一：下载未签名 `.ipa` 侧载（无需 Mac / Xcode）

1. 前往 **[Releases](https://github.com/hogus2037/QingYue/releases)** 下载最新版本的 `QingYue-<version>-unsigned.ipa`（附带 `.sha256` 校验文件）；
   - 如需体验最新 `main` 分支提交，也可在 **[Actions → Build Unsigned IPA](https://github.com/hogus2037/QingYue/actions/workflows/release-ipa.yml)** 手动触发一次构建，在运行结果的 Artifacts 中下载。
2. 使用 **AltStore / SideStore / Sideloadly / TrollStore** 或其他自签工具签名并安装到 iPhone（要求 **iOS 17.0+**）。

### 方式二：使用 Xcode 从源码编译

1. 环境要求：**Xcode 16+**，**iOS 17.0+**。
2. 克隆仓库并创建本地签名配置（已写入 `.gitignore`，不会提交到 Git）：
   ```bash
   git clone https://github.com/hogus2037/QingYue.git
   cd QingYue
   cp Config/Local.xcconfig.example Config/Local.xcconfig
   ```
3. 在 `Config/Local.xcconfig` 中填入你的 Apple Developer Team ID 与自定义 Bundle ID。
4. 用 Xcode 打开 `NovelReader.xcodeproj` 选择真机或模拟器运行，或运行单元测试：
   ```bash
   xcodebuild test -project NovelReader.xcodeproj -scheme NovelReader \
     -destination 'platform=iOS Simulator,name=iPhone 16' \
     CODE_SIGNING_ALLOWED=NO
   ```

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
├── .github/workflows/
│   ├── ci.yml                     # Pull Request / main 单元测试 CI
│   └── release-ipa.yml            # Tag 自动发布 / 手动构建未签名 .ipa
├── Config/
│   ├── Signing.xcconfig           # 默认开源签名配置（不含个人 Team ID）
│   └── Local.xcconfig.example     # 本地真机签名配置模板
├── Packages/
│   └── BookFormatKit/             # 仓内零依赖多格式解析 Local Package（TXT / EPUB / PDF + ebook-cli）
├── NovelReader/
│   ├── App/                       # App 入口、4-Tab 导航、依赖注入容器
│   ├── Core/
│   │   ├── Backup/                # 全量备份恢复（含 Legado JSON 兼容）与 WebDAV 客户端
│   │   ├── Database/              # GRDB 6 表模型与迁移、LZFSE 压缩、仓储层
│   │   ├── Extraction/            # HTTP/WebView 执行器、正文清洗、LegadoKit 宿主桥接
│   │   ├── LocalBooks/            # 轻量化本地导入桥接（调用 BookFormatKit 并写入沙盒/SQLite）
│   │   ├── Pagination/            # CoreText 真分页引擎、排版主题配置
│   │   └── Preload/               # 串行限速预加载调度器
│   └── Features/
│       ├── Bookshelf/             # 书架（列表/宫格、追更角标、即时验证队列）
│       ├── Browser/               # 共享会话内置浏览器与原生阅读提取
│       ├── Reader/                # CoreText 阅读器、HUD、目录管理、换源
│       ├── Settings/              # 「我的」页（缓存管理、书源导出、关于）
│       ├── Shared/                # 共享封面渲染等组件
│       └── Sources/               # 两级书源管理、低功耗测源、跨源搜书、替换规则
└── NovelReaderTests/              # 数据库迁移、分页、正文清洗与规则引擎单元测试
```

底层 Legado 规则解析与 JS 运行时已抽离为独立 MIT 开源 SwiftPM 包：**[LegadoKit](https://github.com/hogus2037/LegadoKit)**（含零第三方依赖的 `LegadoJSKit` 与基于 `SwiftSoup` 的 `LegadoKit`）。

---

## 开源协议 / License

本项目采用 **[GNU General Public License v3.0](LICENSE)** 协议开源。
