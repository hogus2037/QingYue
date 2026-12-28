import SwiftUI
import UIKit

enum BookshelfLayoutMode: String {
    case list
    case grid
}

enum BookshelfSortMode: String, CaseIterable, Identifiable {
    case recentRead
    case recentUpdate
    case title

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recentRead: return "最近阅读"
        case .recentUpdate: return "最近更新"
        case .title: return "书名"
        }
    }

    var symbol: String {
        switch self {
        case .recentRead: return "clock"
        case .recentUpdate: return "sparkles"
        case .title: return "textformat.abc"
        }
    }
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
    let book: BookRecord
    let challengeURL: URL
}

struct BookshelfView: View {
    @Environment(AppContainer.self) private var container
    @AppStorage("novel_reader.bookshelf_layout") private var layoutModeRaw: String = BookshelfLayoutMode.list.rawValue
    @AppStorage("novel_reader.bookshelf_sort") private var sortModeRaw: String = BookshelfSortMode.recentRead.rawValue
    @State private var items: [BookshelfItem] = []
    @State private var totalCacheBytes: Int64 = 0
    @State private var syncingBookIds: Set<String> = []
    @State private var enableT2S = TypographyConfig.load().enableT2S

    // Update badge & refresh feedback state
    @State private var newChapterCounts: [String: Int] = BookshelfView.loadUpdateBadges()
    @State private var statusBanner: String?
    @State private var statusBannerIsHighlight = false
    @State private var bannerTask: Task<Void, Never>?
    @State private var pendingChallenge: BookshelfChallengeTarget?
    @State private var bannerChallenge: BookshelfChallengeTarget?

    private static let updateBadgesKey = "novel_reader.bookshelf_update_badges"

    private var layoutMode: BookshelfLayoutMode {
        BookshelfLayoutMode(rawValue: layoutModeRaw) ?? .list
    }

    private var sortMode: BookshelfSortMode {
        BookshelfSortMode(rawValue: sortModeRaw) ?? .recentRead
    }

    /// Pinned books always float to the top; the rest follow the chosen sort.
    private var sortedItems: [BookshelfItem] {
        guard sortMode != .recentRead else { return items }
        return items.sorted { lhs, rhs in
            if lhs.book.isPinned != rhs.book.isPinned { return lhs.book.isPinned }
            switch sortMode {
            case .recentUpdate:
                return (lhs.book.latestChapterAt ?? 0) > (rhs.book.latestChapterAt ?? 0)
            case .title:
                return display(lhs.book.title) < display(rhs.book.title)
            case .recentRead:
                return lhs.book.lastReadAt > rhs.book.lastReadAt
            }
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
                        Image(systemName: statusBannerIsHighlight ? "sparkles" : "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(statusBannerIsHighlight ? Color(red: 0.84, green: 0.24, blue: 0.22) : .secondary)
                        Text(statusBanner)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Spacer()
                        if let ch = bannerChallenge {
                            Button("去验证") {
                                pendingChallenge = ch
                                bannerChallenge = nil
                            }
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.mini)
                        }
                        Button {
                            withAnimation {
                                self.statusBanner = nil
                                self.bannerChallenge = nil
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
                        ContentUnavailableView(
                            "书架还是空的",
                            systemImage: "books.vertical",
                            description: Text("可以从「浏览器」打开小说章节点击原生阅读，或在「书源」中导入 Legado 书源搜索书籍。")
                        )
                    } else {
                        ScrollView {
                            shelfHeader

                            if layoutMode == .grid {
                                LazyVGrid(columns: gridColumns, spacing: 18) {
                                    ForEach(sortedItems) { item in
                                        bookshelfGridCard(item)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.top, 6)
                                .padding(.bottom, 28)
                            } else {
                                LazyVStack(spacing: 0) {
                                    ForEach(sortedItems) { item in
                                        bookshelfListRow(item)
                                    }
                                }
                                .padding(.bottom, 24)
                            }

                            if totalCacheBytes > 0 {
                                Text("共 \(items.count) 本书 · 本地缓存 \(ByteCountFormatter.string(fromByteCount: totalCacheBytes, countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .padding(.bottom, 20)
                            }
                        }
                        .background(Color(.systemBackground))
                        .refreshable {
                            await enrichAllMissingMetadata(force: true, showSummary: true)
                        }
                    }
                }
            }
            .navigationTitle("书架")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !syncingBookIds.isEmpty {
                        ProgressView()
                            .controlSize(.small)
                    } else if !items.isEmpty {
                        Button {
                            Task { await enrichAllMissingMetadata(force: true, showSummary: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }

                    NavigationLink {
                        SearchBooksView()
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            layoutModeRaw = (layoutMode == .list ? BookshelfLayoutMode.grid : .list).rawValue
                        }
                    } label: {
                        Image(systemName: layoutMode == .list ? "square.grid.2x2" : "list.bullet")
                    }
                }
            }
            .sheet(item: $pendingChallenge) { target in
                ChallengeVerificationSheet(url: target.challengeURL) {
                    Task {
                        let outcome = await enrichBookMetadata(target.book, includeToc: true, force: true)
                        handleSingleRefreshOutcome(book: target.book, outcome: outcome, interactive: false)
                    }
                }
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

    /// Count on the left, sort pill on the right — gives the shelf a header without a heavy bar.
    private var shelfHeader: some View {
        HStack(spacing: 8) {
            Text("\(items.count) 本")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            Menu {
                Picker("排序", selection: Binding(
                    get: { sortMode },
                    set: { sortModeRaw = $0.rawValue }
                )) {
                    ForEach(BookshelfSortMode.allCases) { mode in
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: sortMode.symbol)
                        .font(.caption)
                    Text(sortMode.title)
                        .font(.caption.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(.secondarySystemBackground), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private func openBook(_ book: BookRecord) {
        clearUpdateBadge(for: book.id)
        container.openReader(book: book)
    }

    /// Line 2 of a bookshelf row in 起点 style: "作者 · 阅读至章节名".
    private func readingLineText(_ item: BookshelfItem) -> String {
        let authorName = item.book.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let readingTitle = item.progress?.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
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
                HStack(alignment: .top, spacing: 12) {
                    BookCoverThumbnail(
                        title: display(item.book.title),
                        coverUrl: item.book.coverUrl,
                        referer: item.book.bookUrl,
                        author: item.book.author.map { display($0) }
                    )
                    .frame(width: 54, height: 72)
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

                    VStack(alignment: .leading, spacing: 3) {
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
                        referer: item.book.bookUrl,
                        author: item.book.author.map { display($0) }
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
        if item.book.sourceId != "builtin" {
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
        Button {
            try? container.bookRepo.clearBookCache(bookId: item.book.id)
            reload()
        } label: {
            Label("清理本书缓存", systemImage: "trash.circle")
        }
        Button(role: .destructive) {
            clearUpdateBadge(for: item.book.id)
            try? container.bookRepo.deleteBook(id: item.book.id)
            reload()
        } label: {
            Label("删除书籍", systemImage: "trash")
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

    private func enrichAllMissingMetadata(force: Bool, showSummary: Bool) async {
        let candidates = items.map(\.book).filter { book in
            guard book.sourceId != "builtin" else { return false }
            if force { return true }
            let missingCover = (book.coverUrl ?? "").isEmpty
            let missingAuthor = (book.author ?? "").isEmpty
            let missingToc = book.totalChapters <= 5
            return missingCover || missingAuthor || missingToc
        }

        guard !candidates.isEmpty else {
            if showSummary {
                showBanner("书架已是最新", highlight: false, challenge: nil)
            }
            return
        }

        var updatedBooksCount = 0
        var totalAddedChapters = 0
        var firstChallenge: BookshelfChallengeTarget?
        var challengedCount = 0

        for book in candidates {
            let outcome = await enrichBookMetadata(book, includeToc: book.totalChapters <= 5 || force, force: force)
            switch outcome {
            case .updated(let added):
                updatedBooksCount += 1
                totalAddedChapters += added
            case .challenge(let url):
                challengedCount += 1
                if firstChallenge == nil {
                    firstChallenge = BookshelfChallengeTarget(book: book, challengeURL: url)
                }
            default:
                break
            }
        }

        guard showSummary else { return }
        if updatedBooksCount > 0 {
            let cfSuffix = challengedCount > 0 ? "（另有 \(challengedCount) 本需过人机验证）" : ""
            showBanner(
                "书架更新：\(updatedBooksCount) 本书共新增 \(totalAddedChapters) 章\(cfSuffix)",
                highlight: true,
                challenge: firstChallenge
            )
        } else if challengedCount > 0 {
            showBanner(
                "有 \(challengedCount) 本书触发人机验证，验证后可检查更新",
                highlight: true,
                challenge: firstChallenge
            )
        } else {
            showBanner("书架已是最新（已检查 \(candidates.count) 本）", highlight: false, challenge: nil)
        }
    }

    private func enrichBookMetadata(_ book: BookRecord, includeToc: Bool, force: Bool) async -> RefreshOutcome {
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
                includeToc: includeToc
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
            showBanner("《\(name)》更新 +\(added) 章", highlight: true, challenge: nil)
        case .upToDate:
            showBanner("《\(name)》已是最新章节", highlight: false, challenge: nil)
        case .challenge(let url):
            if interactive {
                pendingChallenge = BookshelfChallengeTarget(book: book, challengeURL: url)
            } else {
                showBanner("《\(name)》需要完成人机验证", highlight: true, challenge: BookshelfChallengeTarget(book: book, challengeURL: url))
            }
        case .failed:
            showBanner("《\(name)》检查更新失败", highlight: false, challenge: nil)
        case .skipped:
            break
        }
    }

    private func showBanner(_ text: String, highlight: Bool, challenge: BookshelfChallengeTarget?) {
        bannerTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            statusBanner = text
            statusBannerIsHighlight = highlight
            bannerChallenge = challenge
        }
        let duration: Double = challenge != nil ? 8.0 : 3.5
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        statusBanner = nil
                        bannerChallenge = nil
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
