import SwiftUI
import Observation
import UIKit
import WebKit

struct BrowserBookmark: Identifiable, Codable, Hashable {
    var id: String = UUID().uuidString
    var title: String
    var url: String
    var createdAt: Double = Date().timeIntervalSince1970
}

struct BrowserHistoryItem: Identifiable, Codable, Hashable {
    var id: String { url }
    var title: String
    var url: String
    var visitedAt: Double = Date().timeIntervalSince1970
}

private enum BrowserStore {
    private static let bookmarksKey = "novel_reader.browser_bookmarks"
    private static let historyKey = "novel_reader.browser_history"

    static func loadBookmarks() -> [BrowserBookmark] {
        guard let data = UserDefaults.standard.data(forKey: bookmarksKey),
              let list = try? JSONDecoder().decode([BrowserBookmark].self, from: data) else {
            return []
        }
        return list
    }

    static func saveBookmarks(_ list: [BrowserBookmark]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: bookmarksKey)
        }
    }

    static func loadHistory() -> [BrowserHistoryItem] {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let list = try? JSONDecoder().decode([BrowserHistoryItem].self, from: data) else {
            return []
        }
        return list
    }

    static func saveHistory(_ list: [BrowserHistoryItem]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}

@MainActor
@Observable
final class BrowserController: NSObject {
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_5) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15"

    let webView: WKWebView
    var addressText: String = ""
    var currentURL: URL?
    var pageTitle: String = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var estimatedProgress: Double = 0
    var isExtracting = false
    var isDesktopMode = false
    var showStartPage = true
    var statusMessage: String?

    var bookmarks: [BrowserBookmark] = BrowserStore.loadBookmarks()
    var history: [BrowserHistoryItem] = BrowserStore.loadHistory()

    private var progressObservation: NSKeyValueObservation?
    private var statusTask: Task<Void, Never>?

    override init() {
        let wv = WKWebView(frame: .zero, configuration: WebSessionManager.shared.makeSharedConfiguration())
        wv.customUserAgent = HTTPExecutor.defaultMobileUA
        wv.allowsBackForwardNavigationGestures = true
        self.webView = wv
        super.init()
        wv.navigationDelegate = self
        progressObservation = wv.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            let progress = change.newValue ?? 0
            Task { @MainActor [weak self] in
                self?.estimatedProgress = progress
            }
        }
    }

    var isCurrentBookmarked: Bool {
        guard let urlStr = currentURL?.absoluteString else { return false }
        return bookmarks.contains(where: { $0.url == urlStr })
    }

    func loadAddress(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.hasPrefix("http://") && !text.hasPrefix("https://") {
            text = "https://" + text
        }
        guard let url = URL(string: text) else {
            flashStatus("网址格式无效")
            return
        }
        addressText = url.absoluteString
        showStartPage = false
        webView.load(URLRequest(url: url))
    }

    func goHome() {
        webView.stopLoading()
        showStartPage = true
        addressText = ""
        isLoading = false
    }

    func toggleDesktopMode() {
        isDesktopMode.toggle()
        webView.customUserAgent = isDesktopMode ? Self.desktopUA : HTTPExecutor.defaultMobileUA
        flashStatus(isDesktopMode ? "已切换为桌面版 UA" : "已切换为移动版 UA")
        if !showStartPage, currentURL != nil {
            webView.reload()
        }
    }

    func clearCurrentHostCookies() async {
        guard let host = currentURL?.host?.lowercased() else {
            flashStatus("当前未打开网页")
            return
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cookies = await store.allCookies()
        var removed = 0
        for cookie in cookies {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if host == domain || host.hasSuffix("." + domain) {
                await store.deleteCookie(cookie)
                removed += 1
            }
        }
        flashStatus("已清除 \(host) 的 \(removed) 条 Cookie")
        if !showStartPage, currentURL != nil {
            webView.reload()
        }
    }

    func toggleBookmarkForCurrentPage() {
        guard let url = currentURL else { return }
        let urlStr = url.absoluteString
        if let idx = bookmarks.firstIndex(where: { $0.url == urlStr }) {
            bookmarks.remove(at: idx)
            BrowserStore.saveBookmarks(bookmarks)
            flashStatus("已取消收藏")
        } else {
            let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = title.isEmpty ? (url.host ?? urlStr) : title
            bookmarks.insert(BrowserBookmark(title: displayTitle, url: urlStr), at: 0)
            BrowserStore.saveBookmarks(bookmarks)
            flashStatus("已添加到书签")
        }
    }

    func addBookmark(title: String, url: String) {
        var normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        if !normalized.hasPrefix("http://") && !normalized.hasPrefix("https://") {
            normalized = "https://" + normalized
        }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = cleanTitle.isEmpty ? (URL(string: normalized)?.host ?? normalized) : cleanTitle
        bookmarks.removeAll(where: { $0.url == normalized })
        bookmarks.insert(BrowserBookmark(title: finalTitle, url: normalized), at: 0)
        BrowserStore.saveBookmarks(bookmarks)
    }

    func removeBookmark(id: String) {
        bookmarks.removeAll(where: { $0.id == id })
        BrowserStore.saveBookmarks(bookmarks)
    }

    func removeHistory(url: String) {
        history.removeAll(where: { $0.url == url })
        BrowserStore.saveHistory(history)
    }

    func clearHistory() {
        history.removeAll()
        BrowserStore.saveHistory(history)
    }

    func flashStatus(_ message: String) {
        statusTask?.cancel()
        statusMessage = message
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            if !Task.isCancelled {
                self?.statusMessage = nil
            }
        }
    }

    func syncState(recordHistory: Bool = false) {
        currentURL = webView.url
        if !showStartPage, let urlStr = webView.url?.absoluteString {
            addressText = urlStr
        }
        pageTitle = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading

        if recordHistory,
           let url = webView.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            let urlStr = url.absoluteString
            let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let item = BrowserHistoryItem(
                title: title.isEmpty ? (url.host ?? urlStr) : title,
                url: urlStr,
                visitedAt: Date().timeIntervalSince1970
            )
            history.removeAll(where: { $0.url == urlStr })
            history.insert(item, at: 0)
            if history.count > 30 {
                history = Array(history.prefix(30))
            }
            BrowserStore.saveHistory(history)
        }
    }
}

extension BrowserController: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        Task { @MainActor in self.syncState(recordHistory: false) }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.syncState(recordHistory: true) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.syncState(recordHistory: false) }
    }
}

struct BrowserShellView: View {
    @Environment(AppContainer.self) private var container
    @State private var controller = BrowserController()
    @State private var matchedChapterRule = false
    @State private var showBookmarksSheet = false
    @State private var showAddBookmarkAlert = false
    @State private var newBookmarkTitle = ""
    @State private var newBookmarkURL = ""
    @FocusState private var isAddressFocused: Bool

    private var clipboardURLString: String? {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              (raw.hasPrefix("http://") || raw.hasPrefix("https://")),
              !raw.contains("\n") else {
            return nil
        }
        return raw
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Slim top progress indicator while loading
                if controller.isLoading && !controller.showStartPage {
                    ProgressView(value: min(max(controller.estimatedProgress, 0.05), 1.0))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                        .frame(height: 2)
                }

                // Main content area: full-height WebView or Start Page (Bookmarks + History)
                ZStack(alignment: .bottom) {
                    ManagedWebViewHost(webView: controller.webView)
                        .opacity(controller.showStartPage ? 0 : 1)

                    if controller.showStartPage {
                        startPageView
                    }

                    if let msg = controller.statusMessage {
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.78), in: Capsule())
                            .padding(.bottom, 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(.easeInOut(duration: 0.18), value: controller.statusMessage)

                Divider()

                // Safari-style bottom one-handed dock
                bottomDock
            }
            .navigationBarHidden(true)
            .onChange(of: controller.currentURL) { _, newURL in
                checkChapterURLMatch(newURL)
            }
            .sheet(isPresented: $showBookmarksSheet) {
                bookmarksAndHistorySheet
            }
            .alert("添加书签", isPresented: $showAddBookmarkAlert) {
                TextField("标题（可选）", text: $newBookmarkTitle)
                TextField("网址 https://...", text: $newBookmarkURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("添加") {
                    controller.addBookmark(title: newBookmarkTitle, url: newBookmarkURL)
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: - Start Page (Bookmarks & Recent History)

    private var startPageView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("阅读浏览器")
                            .font(.title2.bold())
                        Text("浏览任意网页，在章节页点底部「原生阅读」即可切换真分页排版")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.top, 12)

                // Clipboard URL shortcut when available
                if let clipURL = clipboardURLString {
                    Button {
                        controller.loadAddress(clipURL)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.on.clipboard")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("粘贴并前往")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(clipURL)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.right.circle.fill")
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                }

                // Bookmarks Grid
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("常用书签")
                            .font(.headline)
                        Spacer()
                        Button {
                            newBookmarkTitle = ""
                            newBookmarkURL = clipboardURLString ?? ""
                            showAddBookmarkAlert = true
                        } label: {
                            Label("添加", systemImage: "plus")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    if controller.bookmarks.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "star")
                                .foregroundStyle(.secondary)
                            Text("还没有书签，点右上角「添加」或在浏览网页时收藏。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 10)], spacing: 10) {
                            ForEach(controller.bookmarks) { bm in
                                Button {
                                    controller.loadAddress(bm.url)
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .fill(Color.accentColor.opacity(0.12))
                                                .frame(width: 44, height: 44)
                                            Text(String(bm.title.prefix(1)))
                                                .font(.headline)
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        Text(bm.title)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .padding(.horizontal, 6)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button(role: .destructive) {
                                        controller.removeBookmark(id: bm.id)
                                    } label: {
                                        Label("删除书签", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }

                // Recent History
                if !controller.history.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("最近访问")
                                .font(.headline)
                            Spacer()
                            Button("清空") {
                                controller.clearHistory()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        VStack(spacing: 0) {
                            ForEach(controller.history.prefix(10)) { item in
                                Button {
                                    controller.loadAddress(item.url)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "clock")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(.subheadline)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(URL(string: item.url)?.host ?? item.url)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2)
                                            .foregroundStyle(.quaternary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        controller.addBookmark(title: item.title, url: item.url)
                                        controller.flashStatus("已加入书签")
                                    } label: {
                                        Label("加入书签", systemImage: "star")
                                    }
                                    Button(role: .destructive) {
                                        controller.removeHistory(url: item.url)
                                    } label: {
                                        Label("删除记录", systemImage: "trash")
                                    }
                                }

                                if item.id != controller.history.prefix(10).last?.id {
                                    Divider().padding(.leading, 34)
                                }
                            }
                        }
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Bottom One-Handed Dock

    private var bottomDock: some View {
        VStack(spacing: 8) {
            // Compact Address Capsule
            HStack(spacing: 8) {
                Image(systemName: controller.showStartPage ? "magnifyingglass" : "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("输入网址或粘贴链接", text: $controller.addressText)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($isAddressFocused)
                    .onSubmit {
                        controller.loadAddress(controller.addressText)
                    }

                if isAddressFocused && !controller.addressText.isEmpty {
                    Button {
                        controller.addressText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                } else if !controller.showStartPage {
                    Button {
                        if controller.isLoading {
                            controller.webView.stopLoading()
                        } else {
                            controller.webView.reload()
                        }
                    } label: {
                        Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: Capsule())

            // Thumb-friendly Navigation + Native Reader Action Row
            HStack(spacing: 4) {
                Button {
                    if controller.canGoBack {
                        controller.webView.goBack()
                    } else if !controller.showStartPage {
                        controller.goHome()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 36, height: 34)
                }
                .disabled(!controller.canGoBack && controller.showStartPage)

                Button {
                    if controller.showStartPage, controller.currentURL != nil {
                        controller.showStartPage = false
                    } else {
                        controller.webView.goForward()
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 36, height: 34)
                }
                .disabled(!controller.canGoForward && !(controller.showStartPage && controller.currentURL != nil))

                Spacer()

                // Primary Native Pagination Trigger
                Button {
                    isAddressFocused = false
                    Task { await openCurrentPageInNativeReader() }
                } label: {
                    HStack(spacing: 6) {
                        if controller.isExtracting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "book.pages")
                        }
                        Text(controller.isExtracting ? "提取中…" : "原生分页阅读")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(matchedChapterRule ? .green : .accentColor)
                .disabled(controller.showStartPage || controller.currentURL == nil || controller.isExtracting)

                Spacer()

                Button {
                    isAddressFocused = false
                    showBookmarksSheet = true
                } label: {
                    Image(systemName: controller.isCurrentBookmarked && !controller.showStartPage ? "star.fill" : "book")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(controller.isCurrentBookmarked && !controller.showStartPage ? .orange : .primary)
                        .frame(width: 36, height: 34)
                }

                Menu {
                    if !controller.showStartPage && controller.currentURL != nil {
                        Button {
                            controller.toggleBookmarkForCurrentPage()
                        } label: {
                            Label(
                                controller.isCurrentBookmarked ? "取消收藏当前页" : "收藏当前网页",
                                systemImage: controller.isCurrentBookmarked ? "star.slash" : "star"
                            )
                        }
                        Button {
                            controller.goHome()
                        } label: {
                            Label("回到浏览器首页", systemImage: "house")
                        }
                        Divider()
                    }

                    Button {
                        controller.toggleDesktopMode()
                    } label: {
                        Label(
                            controller.isDesktopMode ? "切换为移动版网站" : "切换为桌面版网站",
                            systemImage: controller.isDesktopMode ? "iphone" : "desktopcomputer"
                        )
                    }

                    if !controller.showStartPage && controller.currentURL != nil {
                        Button {
                            UIPasteboard.general.string = controller.currentURL?.absoluteString
                            controller.flashStatus("已复制当前链接")
                        } label: {
                            Label("复制当前网址", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            Task { await controller.clearCurrentHostCookies() }
                        } label: {
                            Label("清除当前站点 Cookie", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 36, height: 34)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.bar)
    }

    // MARK: - Bookmarks & History Sheet

    private var bookmarksAndHistorySheet: some View {
        NavigationStack {
            List {
                Section("书签（\(controller.bookmarks.count)）") {
                    if controller.bookmarks.isEmpty {
                        Text("暂无书签，点右上角 + 或在网页中收藏。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.bookmarks) { bm in
                            Button {
                                showBookmarksSheet = false
                                controller.loadAddress(bm.url)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(bm.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(bm.url)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    controller.removeBookmark(id: bm.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                Section {
                    if controller.history.isEmpty {
                        Text("暂无访问历史")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.history) { item in
                            Button {
                                showBookmarksSheet = false
                                controller.loadAddress(item.url)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(item.url)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .swipeActions {
                                Button(role: .destructive) {
                                    controller.removeHistory(url: item.url)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("历史记录")
                        Spacer()
                        if !controller.history.isEmpty {
                            Button("清空") { controller.clearHistory() }
                                .font(.caption)
                                .textCase(nil)
                        }
                    }
                }
            }
            .navigationTitle("书签与历史")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { showBookmarksSheet = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        newBookmarkTitle = controller.showStartPage ? "" : controller.pageTitle
                        newBookmarkURL = controller.showStartPage ? (clipboardURLString ?? "") : (controller.currentURL?.absoluteString ?? "")
                        showAddBookmarkAlert = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Native Reader Extraction

    private func checkChapterURLMatch(_ url: URL?) {
        guard let url else {
            matchedChapterRule = false
            return
        }
        let urlStr = url.absoluteString
        let sources = (try? container.sourceRepo.fetchEnabledSources()) ?? []
        matchedChapterRule = sources.contains { src in
            guard let pattern = src.chapterUrlRegex, !pattern.isEmpty else { return false }
            return urlStr.range(of: pattern, options: .regularExpression) != nil
        }
    }

    private func openCurrentPageInNativeReader() async {
        guard let currentURL = controller.currentURL else { return }
        controller.isExtracting = true
        controller.statusMessage = nil
        defer { controller.isExtracting = false }

        do {
            let extracted = try await WebSessionManager.shared.extractChapterFromLoadedWebView(controller.webView)
            let matchedSource = try? container.sourceRepo.matchingSource(for: currentURL)
            let replaceRules = (try? container.sourceRepo.fetchReplaceRules(enabledOnly: true)) ?? []
            let cleanedBody = TextCleaner.clean(
                extracted.body,
                rules: replaceRules,
                bookTitle: extracted.bookTitle,
                sourceUrl: matchedSource?.sourceUrl ?? currentURL.absoluteString
            )

            let sourceId = matchedSource?.id ?? BookSourceRecord.normalizedId(for: currentURL.scheme.map { "\($0)://\(currentURL.host ?? "web")" } ?? "web")
            let bookKeyUrl = deriveBookURL(from: currentURL, tocUrl: extracted.bookInfoUrl ?? extracted.tocUrl)
            let now = Date().timeIntervalSince1970

            let book: BookRecord
            if var existing = try container.bookRepo.findBook(sourceId: sourceId, bookUrl: bookKeyUrl) {
                existing.lastReadAt = now
                if let toc = extracted.tocUrl, existing.tocUrl == nil { existing.tocUrl = toc }
                if let author = extracted.author, !author.isEmpty, (existing.author ?? "").isEmpty {
                    existing.author = author
                }
                if let cover = extracted.coverUrl, !cover.isEmpty, (existing.coverUrl ?? "").isEmpty {
                    existing.coverUrl = cover
                }
                try container.bookRepo.saveBook(existing)
                book = existing
            } else {
                let title = derivedBookTitle(extracted: extracted, fallbackTitle: controller.pageTitle, url: currentURL)
                let newBook = BookRecord(
                    id: UUID().uuidString,
                    sourceId: sourceId,
                    bookUrl: bookKeyUrl,
                    tocUrl: extracted.tocUrl,
                    title: title,
                    author: extracted.author?.isEmpty == false ? extracted.author : nil,
                    coverUrl: extracted.coverUrl?.isEmpty == false ? extracted.coverUrl : nil,
                    intro: nil,
                    inBookshelf: false,
                    isPinned: false,
                    totalChapters: 1,
                    latestChapterTitle: extracted.title,
                    lastReadAt: now,
                    createdAt: now,
                    updatedAt: now,
                    deletedAt: nil,
                    latestChapterAt: now
                )
                try container.bookRepo.saveBook(newBook)
                book = newBook
            }

            let existingChapters = (try? container.bookRepo.fetchChapters(bookId: book.id)) ?? []
            let nextIndex = (existingChapters.last?.orderIndex ?? -1) + 1
            let chapter = ChapterRecord(
                id: UUID().uuidString,
                bookId: book.id,
                orderIndex: nextIndex,
                title: extracted.title.isEmpty ? "当前章节" : extracted.title,
                url: currentURL.absoluteString,
                prevUrl: extracted.prevUrl,
                nextUrl: extracted.nextUrl,
                isCached: true,
                wordCount: cleanedBody.count,
                fetchedAt: now
            )
            let savedChapter = try container.bookRepo.upsertChapter(chapter)
            try container.bookRepo.saveChapterBody(chapterId: savedChapter.id, text: cleanedBody)

            container.openReader(book: book, chapterId: savedChapter.id)
        } catch {
            controller.flashStatus(error.localizedDescription)
        }
    }

    private func deriveBookURL(from chapterURL: URL, tocUrl: String?) -> String {
        if let tocUrl, !tocUrl.isEmpty { return tocUrl }
        let parts = chapterURL.pathComponents.filter { $0 != "/" }
        if parts.count >= 2, let scheme = chapterURL.scheme, let host = chapterURL.host {
            return "\(scheme)://\(host)/\(parts[0])/\(parts[1])"
        }
        return chapterURL.absoluteString
    }

    private func derivedBookTitle(extracted: ExtractedChapter, fallbackTitle: String, url: URL) -> String {
        if let bt = extracted.bookTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !bt.isEmpty {
            return bt
        }
        let pieces = fallbackTitle.components(separatedBy: CharacterSet(charactersIn: "-_|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if pieces.count >= 2 { return pieces[1] }
        return pieces.first ?? (url.host ?? "网页小说")
    }
}

private struct ManagedWebViewHost: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView {
        webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
