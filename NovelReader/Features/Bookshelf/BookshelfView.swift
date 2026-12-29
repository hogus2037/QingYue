import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum BookshelfLayoutMode: String {
    case list
    case grid
}

/// List/grid row highlight on press — plain ButtonStyle only dims content, a soft fill reads as "tappable".
private struct ShelfPressStyle: ButtonStyle {
    var cornerRadius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.06 : 0))
            )
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct BookshelfChallengeTarget: Identifiable {
    let id = UUID()
    let host: String
    let challengeURL: URL
    var books: [BookRecord]
}

struct BookshelfView: View {
    @Environment(AppContainer.self) private var container
    @AppStorage("novel_reader.bookshelf_layout") private var layoutModeRaw: String = BookshelfLayoutMode.list.rawValue
    @State private var items: [BookshelfItem] = []
    @State private var shelfQuery = ""
    @State private var showCrossSearch = false
    @State private var crossQuery = ""
    @State private var totalCacheBytes: Int64 = 0
    @State private var syncingBookIds: Set<String> = []
    @State private var enableT2S = TypographyConfig.load().enableT2S

    // Update badge & refresh feedback state
    @State private var newChapterCounts: [String: Int] = BookshelfView.loadUpdateBadges()
    @State private var statusBanner: String?
    @State private var statusBannerIsHighlight = false
    @State private var bannerTask: Task<Void, Never>?
    @State private var activeChallengeSheet: BookshelfChallengeTarget?
    @State private var pendingChallenges: [BookshelfChallengeTarget] = []
    @State private var showLocalBookImporter = false
    @State private var isImportingLocalBooks = false

    private static var localBookContentTypes: [UTType] {
        var types: [UTType] = [.plainText, .pdf]
        if let epub = UTType(filenameExtension: "epub") {
            types.append(epub)
        }
        if let cbz = UTType(filenameExtension: "cbz") {
            types.append(cbz)
        }
        if types.count < 4 {
            types.append(.data)
        }
        return types
    }

    private var bannerChallenge: BookshelfChallengeTarget? {
        pendingChallenges.first
    }

    private static let updateBadgesKey = "novel_reader.bookshelf_update_badges"

    private var layoutMode: BookshelfLayoutMode {
        BookshelfLayoutMode(rawValue: layoutModeRaw) ?? .list
    }

    /// Shelf list filtered by the system pull-down search field (title or author, T2S-aware).
    private var filteredItems: [BookshelfItem] {
        let keyword = shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return items }
        let needle = display(keyword).lowercased()
        return items.filter { item in
            display(item.book.title).lowercased().contains(needle)
                || (item.book.author.map { display($0).lowercased().contains(needle) } ?? false)
        }
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let statusBanner {
                    HStack(spacing: 10) {
                        Image(systemName: bannerChallenge != nil ? "shield.lefthalf.filled" : (statusBannerIsHighlight ? "sparkles" : "checkmark.circle.fill"))
                            .font(.caption)
                            .foregroundStyle(bannerChallenge != nil ? .orange : (statusBannerIsHighlight ? Color(red: 0.84, green: 0.24, blue: 0.22) : .secondary))
                        Text(statusBanner)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer()
                        if let ch = bannerChallenge {
                            Button("去验证") {
                                activeChallengeSheet = ch
                            }
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                        }
                        Button {
                            bannerTask?.cancel()
                            withAnimation {
                                self.statusBanner = nil
                                self.pendingChallenges.removeAll()
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground))
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                Group {
                    if items.isEmpty {
                        VStack(spacing: 16) {
                            ContentUnavailableView(
                                "书架还是空的",
                                systemImage: "books.vertical",
                                description: Text("可以从「浏览器」打开小说章节、在「书源」中导入书源搜书，或直接导入本地 TXT / EPUB / PDF / CBZ。")
                            )
                            Button {
                                showLocalBookImporter = true
                            } label: {
                                Label("导入本地 TXT / EPUB / PDF / CBZ", systemImage: "doc.badge.plus")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else if filteredItems.isEmpty {
                        ContentUnavailableView.search(text: shelfQuery)
                    } else {
                        // List (not ScrollView): only List natively hosts pull-to-reveal search AND pull-to-refresh together.
                        List {
                            if layoutMode == .grid {
                                Section {
                                    LazyVGrid(columns: gridColumns, spacing: 18) {
                                        ForEach(filteredItems) { item in
                                            bookshelfGridCard(item)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.top, 6)
                                    .padding(.bottom, 28)
                                }
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            } else {
                                ForEach(filteredItems) { item in
                                    bookshelfListRow(item)
                                        .listRowSeparator(.hidden)
                                        .listRowInsets(EdgeInsets())
                                        .listRowBackground(Color.clear)
                                }
                            }

                            if totalCacheBytes > 0 {
                                Text("共 \(items.count) 本书 · 本地缓存 \(ByteCountFormatter.string(fromByteCount: totalCacheBytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .listRowInsets(EdgeInsets())
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                            }
                        }
                        .listStyle(.plain)
                        .refreshable {
                            await enrichAllMissingMetadata(force: true, showSummary: true)
                        }
                    }
                }
            }
            .navigationTitle("书架")
            // 系统下拉搜索：输入时过滤书架，回车带着词进跨源搜书（Legado 同款双逻辑）
            .searchable(text: $shelfQuery, prompt: "搜索书架 · 回车跨源搜书")
            .onSubmit(of: .search) {
                let keyword = shelfQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !keyword.isEmpty else { return }
                crossQuery = keyword
                showCrossSearch = true
            }
            .navigationDestination(isPresented: $showCrossSearch) {
                SearchBooksView(initialQuery: crossQuery)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !syncingBookIds.isEmpty || isImportingLocalBooks {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button {
                        showLocalBookImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .disabled(isImportingLocalBooks)
                    .accessibilityLabel("导入本地 TXT、EPUB、PDF 或 CBZ")

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            layoutModeRaw = (layoutMode == .list ? BookshelfLayoutMode.grid : .list).rawValue
                        }
                    } label: {
                        Image(systemName: layoutMode == .list ? "square.grid.2x2" : "list.bullet")
                    }
                }
            }
            .fileImporter(
                isPresented: $showLocalBookImporter,
                allowedContentTypes: Self.localBookContentTypes,
                allowsMultipleSelection: true
            ) { result in
                handleLocalBookImport(result)
            }
            .sheet(item: $activeChallengeSheet) { target in
                ChallengeVerificationSheet(url: target.challengeURL) {
                    Task {
                        await retryBooksAfterChallenge(target)
                    }
                }
            }
            .sensoryFeedback(.success, trigger: statusBanner) { _, new in
                new != nil && statusBannerIsHighlight && bannerChallenge == nil
            }
            .sensoryFeedback(.warning, trigger: statusBanner) { _, new in
                new != nil && bannerChallenge != nil
            }
            .onAppear {
                enableT2S = TypographyConfig.load().enableT2S
                reload()
                Task { await enrichAllMissingMetadata(force: false, showSummary: false) }
            }
            .onChange(of: container.bookshelfRefreshToken) { _, _ in
                enableT2S = TypographyConfig.load().enableT2S
                reload()
                Task { await enrichAllMissingMetadata(force: false, showSummary: false) }
            }
        }
    }

    private func display(_ raw: String) -> String {
        enableT2S ? TextCleaner.convertTraditionalToSimplified(raw) : raw
    }

    private func openBook(_ book: BookRecord) {
        clearUpdateBadge(for: book.id)
        container.openReader(book: book)
    }

    /// Line 2 of a bookshelf row in 起点 style: "作者 · 阅读至章节名".
    /// When the reader is already on the newest chapter, "阅读至" would repeat line 3's chapter name,
    /// so the line collapses to just the author.
    private func readingLineText(_ item: BookshelfItem) -> String {
        let authorName = item.book.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let readingTitle = item.progress?.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let latestTitle = item.book.latestChapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        func normalized(_ raw: String) -> String {
            display(raw).split(whereSeparator: { $0.isWhitespace }).joined()
        }

        let caughtUp = !readingTitle.isEmpty
            && !latestTitle.isEmpty
            && normalized(readingTitle) == normalized(latestTitle)

        if caughtUp { return authorName.isEmpty ? "" : display(authorName) }
        if !authorName.isEmpty && !readingTitle.isEmpty {
            return "\(display(authorName)) · 阅读至\(display(readingTitle))"
        }
        if !authorName.isEmpty { return display(authorName) }
        if !readingTitle.isEmpty { return "阅读至\(display(readingTitle))" }
        return ""
    }

    /// Compact relative time in 起点 style: 刚刚 / 12分钟前 / 3小时前 / 2天前 / 4月前 / 7年前.
    private func relativeTimeText(_ timestamp: Double?) -> String {
        guard let timestamp, timestamp > 0 else { return "" }
        let seconds = max(0, Date().timeIntervalSince1970 - timestamp)
        if seconds < 60 { return "刚刚" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)分钟前" }
        let hours = Int(seconds / 3600)
        if hours < 24 { return "\(hours)小时前" }
        let days = Int(seconds / 86400)
        if days < 30 { return "\(days)天前" }
        let months = days / 30
        if months < 12 { return "\(months)月前" }
        return "\(months / 12)年前"
    }

    private func bookshelfListRow(_ item: BookshelfItem) -> some View {
        let newCount = newChapterCounts[item.book.id] ?? 0

        return HStack(alignment: .top, spacing: 0) {
            Button {
                openBook(item.book)
            } label: {
                HStack(alignment: .top, spacing: 14) {
                    BookCoverThumbnail(
                        title: display(item.book.title),
                        coverUrl: item.book.coverUrl,
                        referer: item.book.bookUrl
                    )
                    .frame(width: 64, height: 88)
                    .overlay {
                        if syncingBookIds.contains(item.book.id) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.black.opacity(0.35))
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                        }
                    }

                    // Top-aligned with the cover; spacing spreads the three lines over the full cover height (88pt).
                    VStack(alignment: .leading, spacing: 11) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            if item.book.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color(red: 0.84, green: 0.24, blue: 0.22))
                            }
                            Text(display(item.book.title))
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            // 起点式：有新章时只在书名后点一个小红点
                            if newCount > 0 {
                                Circle()
                                    .fill(Color(red: 0.86, green: 0.22, blue: 0.20))
                                    .frame(width: 6, height: 6)
                                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 2 }
                            }
                            Spacer(minLength: 0)
                        }

                        // Line 2: 作者 · 阅读至 章节名
                        let readingLine = readingLineText(item)
                        if !readingLine.isEmpty {
                            Text(readingLine)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        // Line 3: 4月前 · 第74章 赤锋（比第二行更弱一档，形成层次）
                        if let latest = item.book.latestChapterTitle, !latest.isEmpty {
                            let relative = relativeTimeText(item.book.latestChapterAt)
                            Text(relative.isEmpty ? display(latest) : "\(relative) · \(display(latest))")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.trailing, 2)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(ShelfPressStyle())
            .contextMenu {
                bookContextMenu(item)
            }

            // 起点式右侧「···」菜单（与书名行对齐）
            Menu {
                bookContextMenu(item)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .frame(width: 40, height: 30)
                    .contentShape(Rectangle())
            }
            .padding(.top, 8)
            .padding(.trailing, 4)
        }
    }

    private func bookshelfGridCard(_ item: BookshelfItem) -> some View {
        let newCount = newChapterCounts[item.book.id] ?? 0

        return Button {
            openBook(item.book)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    BookCoverThumbnail(
                        title: display(item.book.title),
                        coverUrl: item.book.coverUrl,
                        referer: item.book.bookUrl
                    )
                    .aspectRatio(3.0 / 4.1, contentMode: .fit)
                    .overlay {
                        if syncingBookIds.contains(item.book.id) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.black.opacity(0.35))
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                        }
                    }

                    // 与列表一致：只用红点表示有更新，不再堆各种胶囊
                    if newCount > 0 {
                        Circle()
                            .fill(Color(red: 0.86, green: 0.22, blue: 0.20))
                            .frame(width: 9, height: 9)
                            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                            .padding(7)
                    } else if item.book.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(Color(red: 0.84, green: 0.24, blue: 0.22), in: Circle())
                            .padding(6)
                    }
                }

                Text(display(item.book.title))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if newCount > 0, let latest = item.book.latestChapterTitle, !latest.isEmpty {
                    Text(display(latest))
                        .font(.caption)
                        .foregroundStyle(Color(red: 0.84, green: 0.24, blue: 0.22))
                        .lineLimit(1)
                } else if let author = item.book.author, !author.isEmpty {
                    Text(display(author))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if item.effectiveTotalChapters > 1 {
                    Text("共 \(item.effectiveTotalChapters) 章")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, 2)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(ShelfPressStyle(cornerRadius: 10))
        .contextMenu {
            bookContextMenu(item)
        }
    }

    @ViewBuilder
    private func bookContextMenu(_ item: BookshelfItem) -> some View {
        let isOfflineLocal = item.book.sourceId == "builtin" || item.book.sourceId == "local"
        if !isOfflineLocal {
            Button {
                Task {
                    let outcome = await enrichBookMetadata(item.book, includeToc: true, force: true)
                    handleSingleRefreshOutcome(book: item.book, outcome: outcome, interactive: true)
                }
            } label: {
                Label("检查更新（刷新封面与目录）", systemImage: "arrow.clockwise")
            }
        }
        if (newChapterCounts[item.book.id] ?? 0) > 0 {
            Button {
                clearUpdateBadge(for: item.book.id)
            } label: {
                Label("标记更新已读", systemImage: "checkmark.circle")
            }
        }
        Button {
            try? container.bookRepo.setPinned(bookId: item.book.id, pinned: !item.book.isPinned)
            reload()
        } label: {
            Label(item.book.isPinned ? "取消置顶" : "置顶", systemImage: item.book.isPinned ? "pin.slash" : "pin")
        }
        if !isOfflineLocal {
            Button {
                try? container.bookRepo.clearBookCache(bookId: item.book.id)
                reload()
            } label: {
                Label("清理本书缓存", systemImage: "trash.circle")
            }
        } else if let shareFileURL = item.book.localPDFFileURL ?? item.book.localCBZFileURL,
                  FileManager.default.fileExists(atPath: shareFileURL.path) {
            ShareLink(item: shareFileURL) {
                Label("分享原文件", systemImage: "square.and.arrow.up")
            }
        }
        Button(role: .destructive) {
            clearUpdateBadge(for: item.book.id)
            if item.book.sourceId == "local" {
                LocalBookImporter.deleteLocalAssets(for: item.book)
            }
            try? container.bookRepo.deleteBook(id: item.book.id)
            reload()
        } label: {
            Label("删除书籍", systemImage: "trash")
        }
    }

    private func handleLocalBookImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            showBanner("选择文件失败：\(error.localizedDescription)", highlight: false)
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImportingLocalBooks = true
            let bookRepo = container.bookRepo
            Task.detached(priority: .userInitiated) {
                var importedBooks: [BookRecord] = []
                var lastError: String?
                for url in urls {
                    do {
                        let book = try LocalBookImporter.importFile(at: url, bookRepo: bookRepo)
                        importedBooks.append(book)
                    } catch {
                        lastError = "\(url.lastPathComponent)：\(error.localizedDescription)"
                    }
                }
                await MainActor.run {
                    isImportingLocalBooks = false
                    reload()
                    if importedBooks.count == 1, let single = importedBooks.first {
                        let unit = single.isFixedPageLocalBook ? "页" : "章"
                        showBanner("已导入《\(single.title)》（共 \(single.totalChapters) \(unit)）", highlight: true)
                    } else if importedBooks.count > 1 {
                        showBanner("已导入 \(importedBooks.count) 本本地电子书", highlight: true)
                    } else if let lastError {
                        showBanner("导入失败：\(lastError)", highlight: false)
                    }
                }
            }
        }
    }

    private func reload() {
        items = (try? container.bookRepo.fetchBookshelf()) ?? []
        totalCacheBytes = (try? container.bookRepo.totalCacheBytes()) ?? 0
    }

    // MARK: - Update Sync & Badges

    private enum RefreshOutcome {
        case updated(addedChapters: Int)
        case upToDate
        case challenge(URL)
        case skipped
        case failed
    }

    private func hostKey(for book: BookRecord, fallbackURL: URL? = nil) -> String {
        if let h = fallbackURL?.host?.lowercased(), !h.isEmpty { return h }
        if let h = URL(string: book.bookUrl)?.host?.lowercased(), !h.isEmpty { return h }
        return book.sourceId.lowercased()
    }

    private func enqueueChallenge(book: BookRecord, url: URL, presentBanner: Bool) {
        let host = hostKey(for: book, fallbackURL: url)
        if let idx = pendingChallenges.firstIndex(where: { $0.host == host }) {
            if !pendingChallenges[idx].books.contains(where: { $0.id == book.id }) {
                pendingChallenges[idx].books.append(book)
            }
        } else {
            pendingChallenges.append(BookshelfChallengeTarget(host: host, challengeURL: url, books: [book]))
        }
        if presentBanner {
            presentChallengeBanner()
        }
    }

    private func presentChallengeBanner(prefix: String? = nil) {
        guard let first = pendingChallenges.first else { return }
        let totalBooks = pendingChallenges.reduce(0) { $0 + $1.books.count }
        let siteCount = pendingChallenges.count
        let challengeText: String
        if siteCount > 1 {
            challengeText = "\(first.host) 等 \(siteCount) 个站点（\(totalBooks) 本）触发人机验证"
        } else if totalBooks > 1 {
            challengeText = "\(first.host) 有 \(totalBooks) 本书触发人机验证"
        } else if let only = first.books.first {
            challengeText = "《\(display(only.title))》触发人机验证"
        } else {
            challengeText = "\(first.host) 触发人机验证"
        }
        let message = prefix.map { "\($0)；\(challengeText)" } ?? challengeText
        showBanner(message, highlight: true, autoDismiss: false)
    }

    private func enrichAllMissingMetadata(force: Bool, showSummary: Bool) async {
        let candidates = items.map(\.book).filter { book in
            guard book.sourceId != "builtin" && book.sourceId != "local" else { return false }
            if force { return true }
            let missingCover = (book.coverUrl ?? "").isEmpty
            let missingAuthor = (book.author ?? "").isEmpty
            let missingToc = book.totalChapters <= 5
            return missingCover || missingAuthor || missingToc
        }

        if force {
            pendingChallenges.removeAll()
        }

        guard !candidates.isEmpty else {
            if showSummary {
                showBanner("书架已是最新", highlight: false)
            }
            return
        }

        var updatedBooksCount = 0
        var totalAddedChapters = 0
        var challengedHosts: [String: URL] = [:]

        for book in candidates {
            let bookHost = hostKey(for: book)
            // Same site already hit a challenge in this pass: queue it immediately instead of waiting on another blocked request.
            if let existingChallengeURL = challengedHosts[bookHost] {
                enqueueChallenge(book: book, url: existingChallengeURL, presentBanner: true)
                continue
            }

            let outcome = await enrichBookMetadata(book, includeToc: book.totalChapters <= 5 || force, force: force)
            switch outcome {
            case .updated(let added):
                updatedBooksCount += 1
                totalAddedChapters += added
            case .challenge(let url):
                let actualHost = hostKey(for: book, fallbackURL: url)
                challengedHosts[actualHost] = url
                challengedHosts[bookHost] = url
                // Surface the verification banner immediately instead of waiting for every other book to finish.
                enqueueChallenge(book: book, url: url, presentBanner: true)
            default:
                break
            }
        }

        if !pendingChallenges.isEmpty {
            let prefix = updatedBooksCount > 0 ? "已更新 \(updatedBooksCount) 本（+\(totalAddedChapters) 章）" : nil
            presentChallengeBanner(prefix: prefix)
            return
        }

        guard showSummary else { return }
        if updatedBooksCount > 0 {
            showBanner("书架更新：\(updatedBooksCount) 本书共新增 \(totalAddedChapters) 章", highlight: true)
        } else {
            showBanner("书架已是最新（已检查 \(candidates.count) 本）", highlight: false)
        }
    }

    private func retryBooksAfterChallenge(_ target: BookshelfChallengeTarget) async {
        pendingChallenges.removeAll { $0.host == target.host }

        var updatedCount = 0
        var addedChapters = 0
        var stillChallenged: [(BookRecord, URL)] = []

        for book in target.books {
            let outcome = await enrichBookMetadata(book, includeToc: true, force: true, forceWebView: true)
            switch outcome {
            case .updated(let added):
                updatedCount += 1
                addedChapters += added
            case .challenge(let url):
                stillChallenged.append((book, url))
            default:
                break
            }
        }

        for (book, url) in stillChallenged {
            enqueueChallenge(book: book, url: url, presentBanner: false)
        }

        let summaryPrefix: String?
        if updatedCount > 0 {
            summaryPrefix = "已更新 \(updatedCount) 本（+\(addedChapters) 章）"
        } else if stillChallenged.isEmpty {
            summaryPrefix = target.books.count == 1
                ? "《\(display(target.books[0].title))》已是最新章节"
                : "\(target.host) 共 \(target.books.count) 本已是最新"
        } else {
            summaryPrefix = nil
        }

        if !pendingChallenges.isEmpty {
            presentChallengeBanner(prefix: summaryPrefix)
        } else if let summaryPrefix {
            showBanner(summaryPrefix, highlight: updatedCount > 0)
        }
    }

    private func enrichBookMetadata(_ book: BookRecord, includeToc: Bool, force: Bool, forceWebView: Bool = false) async -> RefreshOutcome {
        guard !syncingBookIds.contains(book.id) else { return .skipped }
        syncingBookIds.insert(book.id)
        defer { syncingBookIds.remove(book.id) }

        let source = try? container.sourceRepo.fetchSource(id: book.sourceId)
        let existingChapters = (try? container.bookRepo.fetchChapters(bookId: book.id)) ?? []
        let existingUrls = Set(existingChapters.map(\.url))
        let hadMultiChapterToc = existingChapters.count > 1

        do {
            let result = try await container.contentService.fetchBookInfoAndToc(
                bookUrl: book.bookUrl,
                tocUrl: book.tocUrl,
                sampleChapterUrl: existingChapters.first?.url,
                sourceRecord: source,
                includeToc: includeToc,
                forceWebView: forceWebView
            )

            var updated = (try? container.bookRepo.fetchBook(id: book.id)) ?? book
            var changed = false

            if let title = result.metadata.title, !title.isEmpty,
               (force || updated.title.isEmpty || updated.title == "网页小说") {
                updated.title = title
                changed = true
            }
            if let author = result.metadata.author, !author.isEmpty, (force || (updated.author ?? "").isEmpty) {
                updated.author = author
                changed = true
            }
            if let cover = result.metadata.coverUrl, !cover.isEmpty, (force || (updated.coverUrl ?? "").isEmpty) {
                updated.coverUrl = cover
                changed = true
            }
            if let intro = result.metadata.intro, !intro.isEmpty, (force || (updated.intro ?? "").isEmpty) {
                updated.intro = intro
                changed = true
            }
            if let toc = result.metadata.tocUrl, !toc.isEmpty, updated.tocUrl != toc {
                updated.tocUrl = toc
                changed = true
            }

            if changed {
                updated.updatedAt = Date().timeIntervalSince1970
                try? container.bookRepo.saveBook(updated)
            }

            var addedCount = 0
            if !result.chapters.isEmpty {
                let merged = (try? container.bookRepo.upsertChapters(
                    bookId: updated.id,
                    tocItems: result.chapters.map { ($0.title, $0.url) }
                )) ?? []

                if hadMultiChapterToc {
                    let newlyAddedUrls = merged.filter { !existingUrls.contains($0.url) }.count
                    addedCount = newlyAddedUrls
                    if addedCount > 0 {
                        addUpdateBadge(count: addedCount, for: updated.id)
                    }
                }
            }

            if let cover = updated.coverUrl, !cover.isEmpty {
                _ = await CoverImageCache.shared.loadImage(urlString: cover, referer: updated.bookUrl)
            }

            reload()
            return addedCount > 0 ? .updated(addedChapters: addedCount) : .upToDate
        } catch FetchError.cloudflareChallenge(let url) {
            return .challenge(url)
        } catch {
            return .failed
        }
    }

    private func handleSingleRefreshOutcome(book: BookRecord, outcome: RefreshOutcome, interactive: Bool) {
        let name = display(book.title)
        switch outcome {
        case .updated(let added):
            showBanner("《\(name)》更新 +\(added) 章", highlight: true)
        case .upToDate:
            showBanner("《\(name)》已是最新章节", highlight: false)
        case .challenge(let url):
            let target = BookshelfChallengeTarget(host: hostKey(for: book, fallbackURL: url), challengeURL: url, books: [book])
            if interactive {
                activeChallengeSheet = target
            } else {
                enqueueChallenge(book: book, url: url, presentBanner: true)
            }
        case .failed:
            showBanner("《\(name)》检查更新失败", highlight: false)
        case .skipped:
            break
        }
    }

    private func showBanner(_ text: String, highlight: Bool, autoDismiss: Bool = true) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            statusBanner = text
            statusBannerIsHighlight = highlight
        }
        guard autoDismiss else { return }
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled {
                await MainActor.run {
                    guard self.pendingChallenges.isEmpty else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        self.statusBanner = nil
                    }
                }
            }
        }
    }

    private func addUpdateBadge(count: Int, for bookId: String) {
        guard count > 0 else { return }
        newChapterCounts[bookId] = (newChapterCounts[bookId] ?? 0) + count
        Self.saveUpdateBadges(newChapterCounts)
    }

    private func clearUpdateBadge(for bookId: String) {
        guard newChapterCounts.removeValue(forKey: bookId) != nil else { return }
        Self.saveUpdateBadges(newChapterCounts)
    }

    private static func loadUpdateBadges() -> [String: Int] {
        guard let data = UserDefaults.standard.data(forKey: updateBadgesKey),
              let dict = try? JSONDecoder().decode([String: Int].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func saveUpdateBadges(_ map: [String: Int]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: updateBadgesKey)
        }
    }
}

// BookCoverThumbnail / GeneratedBookCover live in Features/Shared/BookCoverArt.swift
// so the bookshelf and the search results render covers identically.
