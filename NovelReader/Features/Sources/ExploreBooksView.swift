import LegadoKit
import SwiftUI

/// Secondary directory of sources that declare `exploreUrl`, reachable from Sources -> 工具 -> 发现书库.
struct ExploreSourcesDirectoryView: View {
    let sources: [BookSourceRecord]
    @State private var searchText = ""

    private var exploreSources: [BookSourceRecord] {
        let eligible = sources.filter { $0.enabled && $0.hasExplore }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return eligible }
        return eligible.filter { src in
            src.name.localizedCaseInsensitiveContains(q)
                || (src.groupName?.localizedCaseInsensitiveContains(q) ?? false)
                || src.displayHost.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            if exploreSources.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "暂无支持发现页的已启用书源" : "没有匹配的书源",
                    systemImage: "safari",
                    description: Text(searchText.isEmpty ? "导入带有 exploreUrl 配置的 Legado 书源后，可在此按分类浏览书库。" : "尝试更换搜索关键词。")
                )
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else {
                ForEach(exploreSources) { src in
                    NavigationLink {
                        ExploreBooksView(source: src)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(src.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text(src.displayHost)
                                if let group = src.groupName, !group.isEmpty {
                                    Text("·")
                                    Text(group)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $searchText, prompt: "筛选发现书源")
        .navigationTitle("发现书库")
        .navigationBarTitleDisplayMode(.large)
    }
}

/// Browses discovery categories (`exploreUrl`) and paginated book lists (`ruleExplore`) for a single book source.
struct ExploreBooksView: View {
    @Environment(AppContainer.self) private var container
    let source: BookSourceRecord

    @State private var kinds: [LegadoExploreKind] = []
    @State private var isParsingKinds = true
    @State private var selectedKind: LegadoExploreKind?

    @State private var books: [SearchBookResult] = []
    @State private var currentPage = 1
    @State private var isLoading = false
    @State private var hasMore = false
    @State private var errorMessage: String?

    @State private var activeChallengeURL: URL?
    @State private var activeLoginTarget: SourceLoginTarget?
    @State private var enableT2S = TypographyConfig.load().enableT2S

    private var clickableKinds: [LegadoExploreKind] {
        kinds.filter { !$0.isHeader }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !clickableKinds.isEmpty {
                categoryBar
                Divider()
            }

            Group {
                if isParsingKinds {
                    ProgressView("解析发现分类…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if clickableKinds.isEmpty {
                    ContentUnavailableView(
                        "未解析到可用分类",
                        systemImage: "sparkles.rectangle.stack",
                        description: Text("该书源的 exploreUrl 规则可能为空、需要登录后加载，或依赖不支持的脚本。")
                    )
                } else if isLoading && books.isEmpty {
                    ProgressView("加载「\(selectedKind?.title ?? "")」…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage, books.isEmpty {
                    VStack(spacing: 14) {
                        ContentUnavailableView(
                            "加载失败",
                            systemImage: "exclamationmark.triangle",
                            description: Text(errorMessage)
                        )
                        Button("重试") {
                            if let kind = selectedKind {
                                Task { await loadCategory(kind, page: 1, forceWebView: false) }
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if books.isEmpty {
                    ContentUnavailableView(
                        "该分类暂无书籍",
                        systemImage: "books.vertical",
                        description: Text("尝试切换上方其他分类，或刷新页面。")
                    )
                } else {
                    List {
                        ForEach(books) { item in
                            Button {
                                openBook(item)
                            } label: {
                                exploreRow(item)
                            }
                            .buttonStyle(.plain)
                        }

                        if hasMore {
                            HStack {
                                Spacer()
                                if isLoading {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Button("加载下一页（第 \(currentPage + 1) 页）") {
                                        if let kind = selectedKind {
                                            Task { await loadCategory(kind, page: currentPage + 1, forceWebView: false) }
                                        }
                                    }
                                    .font(.subheadline.weight(.medium))
                                }
                                Spacer()
                            }
                            .padding(.vertical, 8)
                            .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .refreshable {
                        if let kind = selectedKind {
                            await loadCategory(kind, page: 1, forceWebView: false)
                        }
                    }
                }
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let loginURL = source.resolvedLoginURL {
                    Button {
                        activeLoginTarget = SourceLoginTarget(sourceName: source.name, loginURL: loginURL)
                    } label: {
                        Image(systemName: "person.badge.key")
                    }
                    .accessibilityLabel("登录站点获取 Cookie")
                }

                if let kind = selectedKind {
                    Button {
                        Task { await loadCategory(kind, page: 1, forceWebView: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                    .accessibilityLabel("刷新当前分类")
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { activeChallengeURL != nil },
            set: { if !$0 { activeChallengeURL = nil } }
        )) {
            if let url = activeChallengeURL {
                ChallengeVerificationSheet(url: url) {
                    activeChallengeURL = nil
                    if let kind = selectedKind {
                        Task { await loadCategory(kind, page: currentPage, forceWebView: true) }
                    }
                }
            }
        }
        .sheet(item: $activeLoginTarget) { target in
            SourceLoginSheet(target: target) {
                if let kind = selectedKind {
                    Task { await loadCategory(kind, page: 1, forceWebView: false) }
                }
            }
        }
        .task(id: source.id) {
            enableT2S = TypographyConfig.load().enableT2S
            await parseKindsAndLoadFirst()
        }
    }

    private var categoryBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(clickableKinds) { kind in
                        let isSelected = selectedKind?.id == kind.id
                        Button {
                            selectedKind = kind
                            Task { await loadCategory(kind, page: 1, forceWebView: false) }
                        } label: {
                            Text(display(kind.title))
                                .font(.caption.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    isSelected ? Color.accentColor : Color(.secondarySystemBackground),
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                        .id(kind.id)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .onChange(of: selectedKind?.id) { _, newId in
                if let newId {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newId, anchor: .center)
                    }
                }
            }
        }
    }

    private func exploreRow(_ item: SearchBookResult) -> some View {
        HStack(alignment: .top, spacing: 12) {
            BookCoverThumbnail(
                title: display(item.title),
                coverUrl: item.coverUrl,
                referer: item.bookUrl,
                cornerRadius: 6
            )
            .frame(width: 52, height: 70)

            VStack(alignment: .leading, spacing: 4) {
                Text(display(item.title))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let author = item.author, !author.isEmpty {
                    Text(display(author))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let intro = item.intro, !intro.isEmpty {
                    Text(display(intro).replacingOccurrences(of: "\n", with: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if let latest = item.latestChapter, !latest.isEmpty {
                    Text(display(latest))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func display(_ raw: String) -> String {
        enableT2S ? TextCleaner.convertTraditionalToSimplified(raw) : raw
    }

    private func parseKindsAndLoadFirst() async {
        isParsingKinds = true
        let rawSource = source
        let parsed: [LegadoExploreKind] = await Task.detached(priority: .userInitiated) {
            guard let legado = rawSource.decodedLegadoSource() else { return [] }
            return ExploreKindsEngine.parse(source: legado)
        }.value

        kinds = parsed
        isParsingKinds = false

        if let first = parsed.first(where: { !$0.isHeader }) {
            selectedKind = first
            await loadCategory(first, page: 1, forceWebView: false)
        }
    }

    private func loadCategory(_ kind: LegadoExploreKind, page: Int, forceWebView: Bool) async {
        guard let urlTemplate = kind.url else { return }
        isLoading = true
        errorMessage = nil
        if page == 1 {
            books = []
            currentPage = 1
        }
        defer { isLoading = false }

        do {
            let fetched = try await container.contentService.fetchExplore(
                urlTemplate: urlTemplate,
                page: page,
                sourceRecord: source,
                forceWebView: forceWebView
            )
            if page == 1 {
                books = fetched
            } else {
                let existingIds = Set(books.map(\.id))
                let uniqueNew = fetched.filter { !existingIds.contains($0.id) }
                books.append(contentsOf: uniqueNew)
            }
            currentPage = page
            let supportsPaging = urlTemplate.contains("{{page}}")
            hasMore = supportsPaging && !fetched.isEmpty
        } catch FetchError.cloudflareChallenge(let url) {
            activeChallengeURL = url
            errorMessage = "触发站点人机验证，请完成验证后重试"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openBook(_ item: SearchBookResult) {
        let now = Date().timeIntervalSince1970
        if var existing = try? container.bookRepo.findBook(sourceId: item.sourceId, bookUrl: item.bookUrl) {
            existing.lastReadAt = now
            if (existing.author ?? "").isEmpty { existing.author = item.author }
            if (existing.coverUrl ?? "").isEmpty { existing.coverUrl = item.coverUrl }
            if (existing.intro ?? "").isEmpty { existing.intro = item.intro }
            try? container.bookRepo.saveBook(existing)
            container.openReader(book: existing)
            return
        }

        let created = BookRecord(
            id: UUID().uuidString,
            sourceId: item.sourceId,
            bookUrl: item.bookUrl,
            tocUrl: nil,
            title: item.title,
            author: item.author,
            coverUrl: item.coverUrl,
            intro: item.intro,
            inBookshelf: false,
            isPinned: false,
            totalChapters: 0,
            latestChapterTitle: item.latestChapter,
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil,
            latestChapterAt: now
        )
        try? container.bookRepo.saveBook(created)
        container.openReader(book: created)
    }
}
