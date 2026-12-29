import SwiftUI
import UIKit

/// Visual Form + Raw Legado JSON editor for creating or editing a `BookSourceRecord`.
struct SourceEditorSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    let existing: BookSourceRecord?
    let defaultTestKeyword: String
    let onSaved: () -> Void

    private enum EditorMode: String, CaseIterable, Identifiable {
        case form = "可视化编辑"
        case json = "原始 JSON"
        var id: String { rawValue }
    }

    @State private var mode: EditorMode = .form

    // Base fields
    @State private var name = ""
    @State private var sourceUrl = ""
    @State private var groupName = ""
    @State private var enabled = true
    @State private var preferWebView = false
    @State private var defaultT2S = false
    @State private var weight = 0
    @State private var minRequestIntervalMs = 1500
    @State private var headerText = ""

    // Search rules
    @State private var searchUrl = ""
    @State private var searchBookList = ""
    @State private var searchName = ""
    @State private var searchAuthor = ""
    @State private var searchBookUrl = ""
    @State private var searchCoverUrl = ""
    @State private var searchIntro = ""
    @State private var searchLastChapter = ""

    // Book info rules
    @State private var infoInit = ""
    @State private var infoName = ""
    @State private var infoAuthor = ""
    @State private var infoCoverUrl = ""
    @State private var infoIntro = ""
    @State private var infoTocUrl = ""
    @State private var infoLastChapter = ""

    // TOC rules
    @State private var tocChapterList = ""
    @State private var tocChapterName = ""
    @State private var tocChapterUrl = ""
    @State private var tocNextTocUrl = ""

    // Content rules
    @State private var contentBody = ""
    @State private var contentTitle = ""
    @State private var contentNextUrl = ""
    @State private var contentReplaceRegex = ""

    // Raw JSON mode state
    @State private var rawJsonText = ""
    @State private var errorMessage: String?
    @State private var infoBanner: String?

    // Inline quick test state
    @State private var isTesting = false
    @State private var testStatusText: String?
    @State private var testStatusIsError = false
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var activeExploreSource: BookSourceRecord?
    @State private var activeLoginTarget: SourceLoginTarget?

    // Preserve unknown Legado keys from original rawJson when editing via Form
    @State private var originalExtraDict: [String: Any] = [:]

    init(source: BookSourceRecord?, defaultTestKeyword: String = "凡人", onSaved: @escaping () -> Void) {
        self.existing = source
        self.defaultTestKeyword = defaultTestKeyword
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("编辑模式", selection: $mode) {
                    ForEach(EditorMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .onChange(of: mode) { oldMode, newMode in
                    handleModeSwitch(from: oldMode, to: newMode)
                }

                if let errorMessage {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(errorMessage)
                            .font(.caption)
                            .lineLimit(3)
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.red)
                }

                if let infoBanner {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                        Text(infoBanner)
                            .font(.caption)
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.green)
                }

                if let testStatusText {
                    HStack(spacing: 8) {
                        if isTesting { ProgressView().controlSize(.small) }
                        Text(testStatusText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(testStatusIsError ? .red : .green)
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color(.secondarySystemBackground))
                }

                if mode == .form {
                    formEditor
                } else {
                    jsonEditor
                }
            }
            .navigationTitle(existing == nil ? "新建书源" : "编辑书源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task { await runDraftTest(forceWebView: false) }
                    } label: {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试")
                        }
                    }
                    .disabled(isTesting)

                    Button("保存") {
                        save()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(item: $activeChallenge) { item in
                ChallengeVerificationSheet(url: item.challengeURL) {
                    Task { await runDraftTest(forceWebView: true) }
                }
            }
            .sheet(item: $activeExploreSource) { src in
                NavigationStack {
                    ExploreBooksView(source: src)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("关闭") { activeExploreSource = nil }
                            }
                        }
                }
            }
            .sheet(item: $activeLoginTarget) { target in
                SourceLoginSheet(target: target)
            }
            .onAppear { loadInitialState() }
        }
    }

    // MARK: - Form Editor

    private var liveCompatibilityReport: BookSourceCompatibilityReport? {
        guard let draft = try? buildCurrentDraft(validateRequired: false),
              let legado = draft.decodedLegadoSource() else {
            return nil
        }
        return BookSourceCompatibilityChecker.check(legado)
    }

    @ViewBuilder
    private var compatibilitySection: some View {
        if let report = liveCompatibilityReport {
            Section("兼容性预检") {
                HStack(spacing: 8) {
                    Image(systemName: compatIcon(for: report.level))
                        .foregroundStyle(compatColor(for: report.level))
                    Text(compatTitle(for: report.level))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(compatColor(for: report.level))
                    Spacer(minLength: 8)
                    let tags = compatFeatureSummary(report.features)
                    if !tags.isEmpty {
                        Text(tags)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                ForEach(Array(report.issues.prefix(4).enumerated()), id: \.offset) { _, issue in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(issue.severity == .error ? Color.red : Color.orange)
                            .frame(width: 6, height: 6)
                            .padding(.top, 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(issue.field)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text(localizedIssueMessage(issue))
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                    }
                }

                if let existing, existing.hasExplore {
                    Button {
                        activeExploreSource = existing
                    } label: {
                        Label("浏览发现页", systemImage: "safari")
                    }
                }

                if let existing, let loginURL = existing.resolvedLoginURL {
                    Button {
                        activeLoginTarget = SourceLoginTarget(sourceName: existing.name, loginURL: loginURL)
                    } label: {
                        Label("登录站点（获取 Cookie）", systemImage: "person.badge.key")
                    }
                }
            }
        }
    }

    private func compatIcon(for level: BookSourceCompatibilityLevel) -> String {
        switch level {
        case .compatible: return "checkmark.seal.fill"
        case .partial: return "exclamationmark.triangle.fill"
        case .unsupported: return "xmark.octagon.fill"
        }
    }

    private func compatColor(for level: BookSourceCompatibilityLevel) -> Color {
        switch level {
        case .compatible: return .green
        case .partial: return .orange
        case .unsupported: return .red
        }
    }

    private func compatTitle(for level: BookSourceCompatibilityLevel) -> String {
        switch level {
        case .compatible: return "完全兼容"
        case .partial: return "部分兼容"
        case .unsupported: return "暂不支持"
        }
    }

    private func compatFeatureSummary(_ features: [BookSourceFeature]) -> String {
        let map: [BookSourceFeature: String] = [
            .xpath: "XPath",
            .jsonPath: "JSONPath",
            .putGetVariables: "@put/@get",
            .orgJsoupShim: "org.jsoup",
            .javascript: "JS",
            .postRequest: "POST",
            .customCharset: "Charset",
            .webView: "WebView",
            .login: "登录",
            .explore: "发现"
        ]
        let picked = features.compactMap { map[$0] }
        return picked.prefix(4).joined(separator: " · ")
    }

    private func localizedIssueMessage(_ issue: BookSourceCompatibilityIssue) -> String {
        switch issue.code {
        case "missing_name": return "未填写书源名称"
        case "missing_url": return "未填写书源网址"
        case "non_text_source": return "非文字小说源（音频/图片/文件）暂不支持"
        case "no_entry_url": return "未配置搜索地址或发现地址"
        case "missing_search_url": return "未配置搜索地址（仅发现源）"
        case "unsupported_data_uri": return "暂不支持 data: 协议搜索地址"
        case "requires_webview": return "需要 WebView 渲染通道"
        case "requires_login": return "站点配置了登录页，可能需要手动登录 Cookie"
        case "missing_search_list": return "搜索结果列表规则（bookList）为空"
        case "missing_search_name": return "搜索书名规则（name）为空"
        case "missing_search_book_url": return "搜索详情链接规则（bookUrl）为空"
        case "missing_toc_list": return "目录列表规则（chapterList）为空"
        case "missing_content_rule": return "正文规则（content）为空"
        case "unsupported_java_reflection": return "脚本依赖 Android/JVM 反射类，iOS 端不支持"
        case "interactive_browser_api": return "调用了交互式浏览器脚本接口"
        default: return issue.message
        }
    }

    private var formEditor: some View {
        Form {
            compatibilitySection

            Section("基本信息") {
                labeledField("书源名称", text: $name, placeholder: "例如：示例书源")
                labeledField("书源网址", text: $sourceUrl, placeholder: "https://example.com", keyboard: .URL)
                labeledField("书源分组", text: $groupName, placeholder: "逗号分隔，例如：精品,繁體")
                Toggle("启用此书源", isOn: $enabled)
                Toggle("优先使用 WebView 抓取", isOn: $preferWebView)
                Toggle("默认繁体转简体", isOn: $defaultT2S)
                Stepper("排序权重：\(weight)", value: $weight, in: -100...9999, step: 10)
                Stepper("最小请求间隔：\(minRequestIntervalMs) ms", value: $minRequestIntervalMs, in: 0...10000, step: 250)
                labeledMultiline("请求头 Header (JSON)", text: $headerText, placeholder: #"{"User-Agent":"...","Referer":"..."}"#)
            }

            Section("搜索规则 (ruleSearch)") {
                labeledMultiline("搜索地址 (searchUrl)", text: $searchUrl, placeholder: "/search?q={{key}} 或 url,{\"method\":\"POST\",\"body\":\"...\"}")
                labeledField("结果列表 (bookList)", text: $searchBookList, placeholder: "例如：.book-item 或 $.data.list[*]")
                labeledField("书名 (name)", text: $searchName, placeholder: "h3 a@text")
                labeledField("作者 (author)", text: $searchAuthor, placeholder: ".author@text")
                labeledField("详情页链接 (bookUrl)", text: $searchBookUrl, placeholder: "h3 a@href")
                labeledField("封面链接 (coverUrl)", text: $searchCoverUrl, placeholder: "img@src")
                labeledField("简介 (intro)", text: $searchIntro, placeholder: ".intro@text")
                labeledField("最新章节 (lastChapter)", text: $searchLastChapter, placeholder: ".latest@text")
            }

            Section("书籍详情规则 (ruleBookInfo)") {
                labeledField("预处理 (init)", text: $infoInit, placeholder: "可选，例如 $.data")
                labeledField("书名 (name)", text: $infoName)
                labeledField("作者 (author)", text: $infoAuthor)
                labeledField("封面 (coverUrl)", text: $infoCoverUrl)
                labeledField("简介 (intro)", text: $infoIntro)
                labeledField("目录页链接 (tocUrl)", text: $infoTocUrl, placeholder: "支持模板/CSS/正则/<js>")
                labeledField("最新章节 (lastChapter)", text: $infoLastChapter)
            }

            Section("目录规则 (ruleToc)") {
                labeledField("章节列表 (chapterList)", text: $tocChapterList, placeholder: "例如：#list li a")
                labeledField("章节名 (chapterName)", text: $tocChapterName, placeholder: "text")
                labeledField("章节链接 (chapterUrl)", text: $tocChapterUrl, placeholder: "href")
                labeledField("目录下一页 (nextTocUrl)", text: $tocNextTocUrl, placeholder: "可选")
            }

            Section("正文规则 (ruleContent)") {
                labeledMultiline("正文内容 (content)", text: $contentBody, placeholder: "例如：#content@html 或 #txtcontent0@html")
                labeledField("章节标题 (title)", text: $contentTitle, placeholder: "h1@text")
                labeledField("正文下一页 (nextContentUrl)", text: $contentNextUrl, placeholder: "可选，支持分页拼接")
                labeledMultiline("书源级正文净化 (replaceRegex)", text: $contentReplaceRegex, placeholder: "支持 ##正则##替换 内容，多条换行分隔")
            }

            if existing != nil {
                Section {
                    Button {
                        if let record = try? buildRecordFromForm() {
                            UIPasteboard.general.string = Self.prettyJSON(from: record.rawJson)
                            flashInfo("已复制书源 JSON 到剪贴板")
                        }
                    } label: {
                        Label("复制书源 JSON", systemImage: "doc.on.doc")
                    }
                }
            }
        }
    }

    // MARK: - Raw JSON Editor

    private var jsonEditor: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    formatRawJson()
                } label: {
                    Label("格式化", systemImage: "text.alignleft")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    UIPasteboard.general.string = rawJsonText
                    flashInfo("已复制 JSON")
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    if let pasted = UIPasteboard.general.string, !pasted.isEmpty {
                        rawJsonText = pasted
                        errorMessage = nil
                    }
                } label: {
                    Label("粘贴覆盖", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))

            TextEditor(text: $rawJsonText)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(8)
        }
    }

    // MARK: - Helpers

    private func labeledField(
        _ title: String,
        text: Binding<String>,
        placeholder: String = "",
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder.isEmpty ? title : placeholder, text: text)
                .font(.system(.subheadline, design: keyboard == .URL ? .monospaced : .default))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
        }
        .padding(.vertical, 2)
    }

    private func labeledMultiline(_ title: String, text: Binding<String>, placeholder: String = "") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder.isEmpty ? title : placeholder, text: text, axis: .vertical)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2...6)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.vertical, 2)
    }

    private func loadInitialState() {
        if let existing {
            applyRecordToForm(existing)
            rawJsonText = Self.prettyJSON(from: existing.rawJson)
        } else {
            let template: [String: Any] = [
                "bookSourceName": "",
                "bookSourceUrl": "https://",
                "bookSourceGroup": "自定义",
                "bookSourceType": 0,
                "enabled": true,
                "searchUrl": "",
                "ruleSearch": [
                    "bookList": "",
                    "name": "",
                    "author": "",
                    "bookUrl": ""
                ],
                "ruleBookInfo": [
                    "name": "",
                    "author": "",
                    "intro": "",
                    "tocUrl": ""
                ],
                "ruleToc": [
                    "chapterList": "",
                    "chapterName": "",
                    "chapterUrl": ""
                ],
                "ruleContent": [
                    "content": "",
                    "title": ""
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: template, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                rawJsonText = str
            }
            groupName = "自定义"
        }
    }

    private func applyRecordToForm(_ record: BookSourceRecord) {
        name = record.name
        sourceUrl = record.sourceUrl
        groupName = record.groupName ?? ""
        enabled = record.enabled
        preferWebView = record.preferWebView
        defaultT2S = record.defaultT2S
        weight = record.weight
        minRequestIntervalMs = record.minRequestIntervalMs

        if let data = record.rawJson.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            originalExtraDict = dict
        } else {
            originalExtraDict = [:]
        }

        let legado = record.decodedLegadoSource()
        headerText = legado?.header ?? ""
        searchUrl = legado?.searchUrl ?? ""

        searchBookList = legado?.ruleSearch?.bookList ?? ""
        searchName = legado?.ruleSearch?.name ?? ""
        searchAuthor = legado?.ruleSearch?.author ?? ""
        searchBookUrl = legado?.ruleSearch?.bookUrl ?? ""
        searchCoverUrl = legado?.ruleSearch?.coverUrl ?? ""
        searchIntro = legado?.ruleSearch?.intro ?? ""
        searchLastChapter = legado?.ruleSearch?.lastChapter ?? ""

        infoInit = legado?.ruleBookInfo?.initRule ?? ""
        infoName = legado?.ruleBookInfo?.name ?? ""
        infoAuthor = legado?.ruleBookInfo?.author ?? ""
        infoCoverUrl = legado?.ruleBookInfo?.coverUrl ?? ""
        infoIntro = legado?.ruleBookInfo?.intro ?? ""
        infoTocUrl = legado?.ruleBookInfo?.tocUrl ?? ""
        infoLastChapter = legado?.ruleBookInfo?.lastChapter ?? ""

        tocChapterList = legado?.ruleToc?.chapterList ?? ""
        tocChapterName = legado?.ruleToc?.chapterName ?? ""
        tocChapterUrl = legado?.ruleToc?.chapterUrl ?? ""
        tocNextTocUrl = legado?.ruleToc?.nextTocUrl ?? ""

        contentBody = legado?.ruleContent?.content ?? ""
        contentTitle = legado?.ruleContent?.title ?? ""
        contentNextUrl = legado?.ruleContent?.nextContentUrl ?? ""
        contentReplaceRegex = legado?.ruleContent?.replaceRegex ?? ""
    }

    private func handleModeSwitch(from oldMode: EditorMode, to newMode: EditorMode) {
        errorMessage = nil
        if oldMode == .form && newMode == .json {
            if let dict = try? buildMergedDictionaryFromForm(validateRequired: false),
               let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                rawJsonText = str
            }
        } else if oldMode == .json && newMode == .form {
            do {
                let record = try buildRecordFromRawJson(validateRequired: false)
                applyRecordToForm(record)
            } catch {
                errorMessage = "JSON 语法有误，未同步到表单：\(error.localizedDescription)"
            }
        }
    }

    private func formatRawJson() {
        errorMessage = nil
        guard let data = rawJsonText.data(using: .utf8) else { return }
        do {
            let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let pretty = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
            if let str = String(data: pretty, encoding: .utf8) {
                rawJsonText = str
                flashInfo("JSON 格式正确")
            }
        } catch {
            errorMessage = "JSON 格式错误：\(error.localizedDescription)"
        }
    }

    private func trimmedOrNil(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    private func buildMergedDictionaryFromForm(validateRequired: Bool) throws -> [String: Any] {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUrl = sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)

        if validateRequired {
            if trimmedName.isEmpty {
                throw NSError(domain: "SourceEditor", code: 1, userInfo: [NSLocalizedDescriptionKey: "书源名称不能为空"])
            }
            if trimmedUrl.isEmpty {
                throw NSError(domain: "SourceEditor", code: 2, userInfo: [NSLocalizedDescriptionKey: "书源网址不能为空"])
            }
        }

        var dict = originalExtraDict
        dict["bookSourceName"] = trimmedName
        dict["bookSourceUrl"] = trimmedUrl
        dict["bookSourceType"] = dict["bookSourceType"] ?? 0
        dict["enabled"] = enabled
        dict["weight"] = weight

        if let g = trimmedOrNil(groupName) {
            dict["bookSourceGroup"] = g
        } else {
            dict.removeValue(forKey: "bookSourceGroup")
        }

        if let h = trimmedOrNil(headerText) {
            dict["header"] = h
        } else {
            dict.removeValue(forKey: "header")
        }

        if let su = trimmedOrNil(searchUrl) {
            dict["searchUrl"] = su
        } else {
            dict.removeValue(forKey: "searchUrl")
        }

        func mergeRule(key: String, pairs: [(String, String)]) {
            var sub = (dict[key] as? [String: Any]) ?? [:]
            for (k, v) in pairs {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty {
                    sub.removeValue(forKey: k)
                } else {
                    sub[k] = t
                }
            }
            if sub.isEmpty {
                dict.removeValue(forKey: key)
            } else {
                dict[key] = sub
            }
        }

        mergeRule(key: "ruleSearch", pairs: [
            ("bookList", searchBookList),
            ("name", searchName),
            ("author", searchAuthor),
            ("bookUrl", searchBookUrl),
            ("coverUrl", searchCoverUrl),
            ("intro", searchIntro),
            ("lastChapter", searchLastChapter)
        ])

        mergeRule(key: "ruleBookInfo", pairs: [
            ("init", infoInit),
            ("name", infoName),
            ("author", infoAuthor),
            ("coverUrl", infoCoverUrl),
            ("intro", infoIntro),
            ("tocUrl", infoTocUrl),
            ("lastChapter", infoLastChapter)
        ])

        mergeRule(key: "ruleToc", pairs: [
            ("chapterList", tocChapterList),
            ("chapterName", tocChapterName),
            ("chapterUrl", tocChapterUrl),
            ("nextTocUrl", tocNextTocUrl)
        ])

        mergeRule(key: "ruleContent", pairs: [
            ("content", contentBody),
            ("title", contentTitle),
            ("nextContentUrl", contentNextUrl),
            ("replaceRegex", contentReplaceRegex)
        ])

        return dict
    }

    private func buildRecordFromForm(validateRequired: Bool = true) throws -> BookSourceRecord {
        let dict = try buildMergedDictionaryFromForm(validateRequired: validateRequired)
        let data = try JSONSerialization.data(withJSONObject: dict, options: [])
        let rawJson = String(data: data, encoding: .utf8) ?? "{}"
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUrl = sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = BookSourceRecord.normalizedId(for: trimmedUrl.isEmpty ? (existing?.sourceUrl ?? UUID().uuidString) : trimmedUrl)

        return BookSourceRecord(
            id: id,
            sourceUrl: trimmedUrl,
            name: trimmedName,
            groupName: trimmedOrNil(groupName),
            sourceFormat: existing?.sourceFormat ?? SourceFormat.legado.rawValue,
            enabled: enabled,
            weight: weight,
            customOrder: existing?.customOrder ?? 0,
            preferWebView: preferWebView,
            minRequestIntervalMs: minRequestIntervalMs,
            defaultT2S: defaultT2S,
            chapterUrlRegex: existing?.chapterUrlRegex,
            rawJson: rawJson,
            updatedAt: Date().timeIntervalSince1970,
            deletedAt: nil
        )
    }

    private func buildRecordFromRawJson(validateRequired: Bool = true) throws -> BookSourceRecord {
        let cleaned = rawJsonText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        guard let data = cleaned.data(using: .utf8) else {
            throw NSError(domain: "SourceEditor", code: 10, userInfo: [NSLocalizedDescriptionKey: "无效的 UTF-8 文本"])
        }
        let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let dict: [String: Any]
        if let d = obj as? [String: Any] {
            dict = d
        } else if let arr = obj as? [[String: Any]], let first = arr.first {
            dict = first
        } else {
            throw NSError(domain: "SourceEditor", code: 11, userInfo: [NSLocalizedDescriptionKey: "JSON 顶层必须是书源对象"])
        }

        let parsedName = (dict["bookSourceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parsedUrl = (dict["bookSourceUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if validateRequired && (parsedName.isEmpty || parsedUrl.isEmpty) {
            throw NSError(domain: "SourceEditor", code: 12, userInfo: [NSLocalizedDescriptionKey: "JSON 中必须包含非空的 bookSourceName 和 bookSourceUrl"])
        }

        let normalizedData = try JSONSerialization.data(withJSONObject: dict, options: [])
        let normalizedRawJson = String(data: normalizedData, encoding: .utf8) ?? cleaned
        let parsedGroup = (dict["bookSourceGroup"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedEnabled = (dict["enabled"] as? Bool) ?? enabled
        let parsedWeight = (dict["weight"] as? Int) ?? (dict["weight"] as? NSNumber)?.intValue ?? weight
        let id = BookSourceRecord.normalizedId(for: parsedUrl.isEmpty ? (existing?.sourceUrl ?? UUID().uuidString) : parsedUrl)

        return BookSourceRecord(
            id: id,
            sourceUrl: parsedUrl,
            name: parsedName,
            groupName: (parsedGroup?.isEmpty == false) ? parsedGroup : nil,
            sourceFormat: existing?.sourceFormat ?? SourceFormat.legado.rawValue,
            enabled: parsedEnabled,
            weight: parsedWeight,
            customOrder: existing?.customOrder ?? 0,
            preferWebView: preferWebView,
            minRequestIntervalMs: minRequestIntervalMs,
            defaultT2S: defaultT2S,
            chapterUrlRegex: existing?.chapterUrlRegex,
            rawJson: normalizedRawJson,
            updatedAt: Date().timeIntervalSince1970,
            deletedAt: nil
        )
    }

    private func buildCurrentDraft(validateRequired: Bool = true) throws -> BookSourceRecord {
        switch mode {
        case .form:
            return try buildRecordFromForm(validateRequired: validateRequired)
        case .json:
            return try buildRecordFromRawJson(validateRequired: validateRequired)
        }
    }

    private func save() {
        errorMessage = nil
        do {
            let record = try buildCurrentDraft(validateRequired: true)
            try container.sourceRepo.saveEditedSource(record, replacingOldId: existing?.id)
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func runDraftTest(forceWebView: Bool) async {
        errorMessage = nil
        testStatusText = "正在测试当前配置（关键词：\(defaultTestKeyword)）…"
        testStatusIsError = false
        isTesting = true
        defer { isTesting = false }

        do {
            let draft = try buildCurrentDraft(validateRequired: true)
            let started = Date()
            let hits = try await container.contentService.search(
                keyword: defaultTestKeyword,
                sourceRecord: draft,
                forceWebView: forceWebView
            )
            guard let first = hits.first else {
                testStatusIsError = true
                testStatusText = "× 搜索无结果（请检查 searchUrl / ruleSearch）"
                return
            }

            let toc = try? await container.contentService.fetchBookInfoAndToc(
                bookUrl: first.bookUrl,
                tocUrl: nil,
                sampleChapterUrl: nil,
                sourceRecord: draft,
                includeToc: true
            )
            let chapterCount = toc?.chapters.count ?? 0
            let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
            if chapterCount > 0 {
                testStatusIsError = false
                testStatusText = "✓ 通过 · 搜到 \(hits.count) 本 · 首本《\(first.title)》目录 \(chapterCount) 章 · \(ms)ms"
            } else {
                testStatusIsError = true
                testStatusText = "× 搜到 \(hits.count) 本（《\(first.title)》）但目录为空（请检查 ruleBookInfo / ruleToc）"
            }
        } catch FetchError.cloudflareChallenge(let url) {
            testStatusIsError = true
            testStatusText = "🛡️ 触发人机验证，正在弹出验证页…"
            if let draft = try? buildCurrentDraft(validateRequired: false) {
                activeChallenge = PendingSourceChallenge(source: draft, challengeURL: url)
            }
        } catch {
            testStatusIsError = true
            testStatusText = "× 测试失败：\(error.localizedDescription)"
        }
    }

    private func flashInfo(_ msg: String) {
        infoBanner = msg
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            await MainActor.run {
                if infoBanner == msg { infoBanner = nil }
            }
        }
    }

    private static func prettyJSON(from raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return raw
        }
        return str
    }
}
