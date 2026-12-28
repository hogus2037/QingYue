import SwiftUI
import UIKit

/// Aggregated search entry merging the same novel across multiple Legado sources.
private struct AggregatedSearchBook: Identifiable, Hashable {
    let id: String
    let normalizedTitle: String
    var normalizedAuthor: String
    var title: String
    var author: String?
    var coverUrl: String?
    var intro: String?
    var latestChapter: String?
    var variants: [SearchBookResult]
    var matchTier: Int

    var bestVariant: SearchBookResult {
        variants.first!
    }

    var metadataScore: Int {
        var score = 0
        if let c = coverUrl, !c.isEmpty { score += 2 }
        if let a = author, !a.isEmpty { score += 1 }
        if let l = latestChapter, !l.isEmpty { score += 1 }
        if let i = intro, i.count > 10 { score += 1 }
        return score
    }

    var fastestResponseMs: Int {
        variants.map(\.responseTimeMs).filter { $0 > 0 }.min() ?? 9999
    }

    var maxWeight: Int {
        variants.map(\.sourceWeight).max() ?? 0
    }
}

struct PendingSourceChallenge: Identifiable, Hashable {
    var id: String { source.id }
    let source: BookSourceRecord
    let challengeURL: URL
}

private struct DuplicateBookPrompt: Identifiable {
    let id = UUID()
    let existingBook: BookRecord
    let existingSourceName: String
    let candidate: SearchBookResult
    let aggregated: AggregatedSearchBook
}

enum SearchSortMode: String, CaseIterable, Identifiable {
    case relevance
    case mostSources
    case fastest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .relevance: return "综合匹配"
        case .mostSources: return "命中源最多"
        case .fastest: return "响应最快"
        }
    }
}

struct SearchBooksView: View {
    /// Pre-filled keyword when pushed from another page's search bar (submit = cross-source search).
    var initialQuery: String = ""

    @Environment(AppContainer.self) private var container
    @AppStorage("novel_reader.search_sort") private var sortModeRaw: String = SearchSortMode.relevance.rawValue
    @State private var history: [String] = SearchBooksView.loadHistory()
    @State private var query = ""
    @State private var aggregatedBooks: [AggregatedSearchBook] = []
    @State private var rawHitCount = 0
    @State private var isSearching = false
    @State private var completedCount = 0
    @State private var totalCount = 0
    @State private var remainingSources: [BookSourceRecord] = []
    @State private var pendingChallenges: [PendingSourceChallenge] = []
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var statusText: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var webViewSearchTask: Task<Void, Never>?
    @State private var sourcePickerBook: AggregatedSearchBook?
    @State private var duplicatePrompt: DuplicateBookPrompt?
    @State private var enableT2S = TypographyConfig.load().enableT2S

    private var sortMode: SearchSortMode {
        SearchSortMode(rawValue: sortModeRaw) ?? .relevance
    }

    private var displayBooks: [AggregatedSearchBook] {
        switch sortMode {
        case .relevance:
            return aggregatedBooks
        case .mostSources:
            return aggregatedBooks.sorted { $0.variants.count > $1.variants.count }
        case .fastest:
            return aggregatedBooks.sorted {
                let l = $0.bestVariant.responseTimeMs > 0 ? $0.bestVariant.responseTimeMs : Int.max
                let r = $1.bestVariant.responseTimeMs > 0 ? $1.bestVariant.responseTimeMs : Int.max
                return l < r
            }
        }
    }

    var body: some View {
        List {
            if query.isEmpty && !isSearching && !history.isEmpty {
                Section {
                    ForEach(history, id: \.self) { item in
                        Button {
                            query = item
                            startSearch()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Text(item)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                    }
                    .onDelete { offsets in
                        history.remove(atOffsets: offsets)
                        Self.saveHistory(history)
                    }
                } header: {
                    HStack {
                        Text("搜索历史")
                        Spacer()
                        Button("清空") {
                            history.removeAll()
                            Self.saveHistory(history)
                        }
                        .font(.caption.weight(.semibold))
                        .textCase(nil)
                    }
                }
            }

            if isSearching {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("流式搜索（\(completedCount)/\(totalCount)）· 聚合 \(aggregatedBooks.count) 本（\(rawHitCount) 源）")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                        Spacer()
                        Button("停止") {
                            stopSearch()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    ProgressView(value: Double(completedCount), total: Double(max(1, totalCount)))
                        .tint(.accentColor)
                }
                .padding(.vertical, 2)
            } else if let statusText {
                HStack {
                    Text(statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !remainingSources.isEmpty {
                        Button("继续搜下一批") {
                            searchNextBatch()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }

            if !pendingChallenges.isEmpty {
                ForEach(pendingChallenges) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("「\(item.source.name)」触发人机验证")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            Text("通过验证后自动重新搜索该书源")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("去验证") {
                            activeChallenge = item
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.mini)
                    }
                    .padding(.vertical, 2)
                }
            }

            ForEach(displayBooks) { book in
                HStack(alignment: .top, spacing: 12) {
                    BookCoverThumbnail(
                        title: display(book.title),
                        coverUrl: book.coverUrl,
                        referer: book.bestVariant.bookUrl,
                        cornerRadius: 5
                    )
                    .frame(width: 48, height: 66)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(display(book.title))
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            Button {
                                sourcePickerBook = book
                            } label: {
                                if book.variants.count > 1 {
                                    Text("\(book.variants.count) 源")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color(red: 0.84, green: 0.24, blue: 0.22))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color(red: 0.84, green: 0.24, blue: 0.22).opacity(0.12), in: Capsule())
                                } else {
                                    Text(book.bestVariant.sourceName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)
                        }

                        HStack(spacing: 6) {
                            if let author = book.author, !author.isEmpty {
                                Text(display(author))
                            }
                            if let latest = book.latestChapter, !latest.isEmpty {
                                Text("· \(display(latest))")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        if let intro = book.intro, !intro.isEmpty {
                            Text(display(intro))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .onTapGesture {
                    stopSearch()
                    openSearchResult(book.bestVariant, aggregated: book)
                }
                .contextMenu {
                    Button {
                        stopSearch()
                        openSearchResult(book.bestVariant, aggregated: book)
                    } label: {
                        Label("用最快书源打开（\(book.bestVariant.sourceName)）", systemImage: "book")
                    }
                    Button {
                        sourcePickerBook = book
                    } label: {
                        Label("选择书源（共 \(book.variants.count) 个）", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
        }
        .navigationTitle("书源搜书")
        .searchable(text: $query, prompt: "输入书名或作者")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("结果排序", selection: Binding(
                        get: { sortMode },
                        set: { sortModeRaw = $0.rawValue }
                    )) {
                        ForEach(SearchSortMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
            }
        }
        .onSubmit(of: .search) {
            startSearch()
        }
        .onAppear {
            enableT2S = TypographyConfig.load().enableT2S
            if !initialQuery.isEmpty && query.isEmpty {
                query = initialQuery
                startSearch()
            }
        }
        .onDisappear {
            stopSearch()
        }
        .sheet(item: $activeChallenge) { item in
            ChallengeVerificationSheet(url: item.challengeURL) {
                pendingChallenges.removeAll(where: { $0.id == item.id })
                retryVerifiedSource(item.source)
            }
        }
        .sheet(item: $sourcePickerBook) { book in
            NavigationStack {
                List(book.variants) { variant in
                    Button {
                        sourcePickerBook = nil
                        stopSearch()
                        openSearchResult(variant, aggregated: book)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(variant.sourceName)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if variant.responseTimeMs > 0 {
                                    Text("\(variant.responseTimeMs) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(variant.responseTimeMs < 1200 ? .green : .secondary)
                                }
                            }
                            if let latest = variant.latestChapter, !latest.isEmpty {
                                Text("最新：\(display(latest))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(variant.bookUrl)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
                .navigationTitle("选择书源 · \(display(book.title))")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("关闭") { sourcePickerBook = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            duplicatePrompt.map { "书架已有同名书籍《\(display($0.existingBook.title))》" } ?? "",
            isPresented: Binding(
                get: { duplicatePrompt != nil },
                set: { if !$0 { duplicatePrompt = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let prompt = duplicatePrompt {
                Button("直接打开已有书籍（\(prompt.existingSourceName)）") {
                    var book = prompt.existingBook
                    book.lastReadAt = Date().timeIntervalSince1970
                    try? container.bookRepo.saveBook(book)
                    duplicatePrompt = nil
                    container.openReader(book: book, candidateSources: prompt.aggregated.variants)
                }

                Button("换源到「\(prompt.candidate.sourceName)」阅读") {
                    let bestAuthor = prompt.candidate.author ?? prompt.aggregated.author
                    let bestCover = prompt.candidate.coverUrl ?? prompt.aggregated.coverUrl
                    let bestIntro = prompt.candidate.intro ?? prompt.aggregated.intro
                    if let switched = try? container.bookRepo.switchBookSourceForDuplicate(
                        bookId: prompt.existingBook.id,
                        newSourceId: prompt.candidate.sourceId,
                        newBookUrl: prompt.candidate.bookUrl,
                        author: bestAuthor,
                        coverUrl: bestCover,
                        intro: bestIntro,
                        latestChapterTitle: prompt.candidate.latestChapter ?? prompt.aggregated.latestChapter
                    ) {
                        duplicatePrompt = nil
                        container.openReader(book: switched, candidateSources: prompt.aggregated.variants)
                    } else {
                        duplicatePrompt = nil
                    }
                }

                Button("仍作为新书单独加入") {
                    let item = prompt.candidate
                    let agg = prompt.aggregated
                    duplicatePrompt = nil
                    createAndOpenBook(item, aggregated: agg)
                }

                Button("取消", role: .cancel) {
                    duplicatePrompt = nil
                }
            }
        } message: {
            if let prompt = duplicatePrompt {
                Text("书架中已存在同名书（当前书源：\(prompt.existingSourceName)）。建议直接打开或切换书源以保留阅读进度。")
            }
        }
    }

    private func display(_ raw: String) -> String {
        enableT2S ? TextCleaner.convertTraditionalToSimplified(raw) : raw
    }

    private static let historyKey = "novel_reader.search_history"

    private static func loadHistory() -> [String] {
        UserDefaults.standard.stringArray(forKey: historyKey) ?? []
    }

    private static func saveHistory(_ list: [String]) {
        UserDefaults.standard.set(list, forKey: historyKey)
    }

    private func stopSearch() {
        searchTask?.cancel()
        searchTask = nil
        webViewSearchTask?.cancel()
        webViewSearchTask = nil
        isSearching = false
    }

    private func startSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var updated = history.filter { $0 != trimmed }
        updated.insert(trimmed, at: 0)
        if updated.count > 12 { updated = Array(updated.prefix(12)) }
        history = updated
        Self.saveHistory(updated)

        stopSearch()
        aggregatedBooks = []
        rawHitCount = 0
        pendingChallenges = []
        statusText = nil
        completedCount = 0
        totalCount = 0
        remainingSources = []

        let enabledWithSearch = ((try? container.sourceRepo.fetchEnabledSources()) ?? []).filter { src in
            guard let searchUrl = src.decodedLegadoSource()?.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !searchUrl.isEmpty,
                  !searchUrl.hasPrefix("data:") else { return false }
            return LegadoJSRuntime.detectUnsupportedJavaReflection(in: searchUrl) == nil
        }

        let webViewSources = enabledWithSearch.filter { $0.preferWebView || ($0.decodedLegadoSource()?.searchUrl?.contains("\"webView\"") == true) }
        let httpSources = enabledWithSearch.filter { !$0.preferWebView && !($0.decodedLegadoSource()?.searchUrl?.contains("\"webView\"") == true) }

        if httpSources.isEmpty && webViewSources.isEmpty {
            statusText = "当前没有可用的搜索书源，请先导入 Legado 书源。"
            return
        }

        let batchSize = 120
        let firstHTTPBatch = Array(httpSources.prefix(batchSize))
        remainingSources = Array(httpSources.dropFirst(batchSize))

        // Run WebView sources in an independent non-blocking lane alongside 16-way HTTP search
        if !webViewSources.isEmpty {
            runWebViewSearchLane(sources: Array(webViewSources.prefix(8)), keyword: trimmed)
        }
        if !firstHTTPBatch.isEmpty {
            runStreamingBatch(sources: firstHTTPBatch, keyword: trimmed)
        }
    }

    private func retryVerifiedSource(_ source: BookSourceRecord) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalizedKeyword = Self.normalizeKey(trimmed)
        let contentService = container.contentService

        Task {
            do {
                let hits = try await contentService.search(keyword: trimmed, sourceRecord: source, forceWebView: true)
                if !hits.isEmpty {
                    rawHitCount += hits.count
                    mergeAndRank(hits, normalizedKeyword: normalizedKeyword)
                }
            } catch FetchError.cloudflareChallenge(let url) {
                let item = PendingSourceChallenge(source: source, challengeURL: url)
                if !pendingChallenges.contains(where: { $0.id == item.id }) {
                    pendingChallenges.append(item)
                }
            } catch {
                // Ignore transient errors on manual retry
            }
        }
    }

    private func runWebViewSearchLane(sources: [BookSourceRecord], keyword: String) {
        totalCount += sources.count
        isSearching = true

        let contentService = container.contentService
        let normalizedKeyword = Self.normalizeKey(keyword)

        webViewSearchTask = Task {
            for src in sources {
                if Task.isCancelled { break }
                do {
                    let hits = try await contentService.search(keyword: keyword, sourceRecord: src)
                    completedCount += 1
                    if !hits.isEmpty {
                        rawHitCount += hits.count
                        mergeAndRank(hits, normalizedKeyword: normalizedKeyword)
                    }
                } catch FetchError.cloudflareChallenge(let challengeURL) {
                    completedCount += 1
                    let item = PendingSourceChallenge(source: src, challengeURL: challengeURL)
                    if !pendingChallenges.contains(where: { $0.id == item.id }) {
                        pendingChallenges.append(item)
                    }
                } catch {
                    completedCount += 1
                }
            }
            if searchTask == nil {
                isSearching = false
            }
        }
    }

    private func searchNextBatch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !remainingSources.isEmpty else { return }
        let batchSize = 120
        let nextBatch = Array(remainingSources.prefix(batchSize))
        remainingSources = Array(remainingSources.dropFirst(batchSize))
        runStreamingBatch(sources: nextBatch, keyword: trimmed)
    }

    private func runStreamingBatch(sources: [BookSourceRecord], keyword: String) {
        totalCount += sources.count
        isSearching = true

        let contentService = container.contentService
        let normalizedKeyword = Self.normalizeKey(keyword)
        let existingVariantIds = Set(aggregatedBooks.flatMap { $0.variants.map(\.id) })

        searchTask = Task.detached(priority: .userInitiated) {
            let maxConcurrency = 16
            var nextIdx = 0
            var seenVariantIds = existingVariantIds

            enum SingleSearchOutcome: Sendable {
                case hits([SearchBookResult])
                case challenge(BookSourceRecord, URL)
                case empty
            }

            await withTaskGroup(of: SingleSearchOutcome.self) { group in
                let initial = min(maxConcurrency, sources.count)
                while nextIdx < initial {
                    let src = sources[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        do {
                            return .hits(try await contentService.search(keyword: keyword, sourceRecord: src))
                        } catch FetchError.cloudflareChallenge(let url) {
                            return .challenge(src, url)
                        } catch {
                            return .empty
                        }
                    }
                }

                for await outcome in group {
                    if Task.isCancelled { break }
                    switch outcome {
                    case .hits(let batch):
                        var fresh: [SearchBookResult] = []
                        for item in batch {
                            if !seenVariantIds.contains(item.id) {
                                seenVariantIds.insert(item.id)
                                fresh.append(item)
                            }
                        }
                        await MainActor.run {
                            self.completedCount += 1
                            if !fresh.isEmpty {
                                self.rawHitCount += fresh.count
                                self.mergeAndRank(fresh, normalizedKeyword: normalizedKeyword)
                            }
                        }
                    case .challenge(let src, let url):
                        await MainActor.run {
                            self.completedCount += 1
                            let item = PendingSourceChallenge(source: src, challengeURL: url)
                            if !self.pendingChallenges.contains(where: { $0.id == item.id }) {
                                self.pendingChallenges.append(item)
                            }
                        }
                    case .empty:
                        await MainActor.run {
                            self.completedCount += 1
                        }
                    }

                    if nextIdx < sources.count && !Task.isCancelled {
                        let src = sources[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            do {
                                return .hits(try await contentService.search(keyword: keyword, sourceRecord: src))
                            } catch FetchError.cloudflareChallenge(let url) {
                                return .challenge(src, url)
                            } catch {
                                return .empty
                            }
                        }
                    }
                }
            }

            await MainActor.run {
                self.searchTask = nil
                self.isSearching = (self.webViewSearchTask != nil && self.completedCount < self.totalCount)
                if self.aggregatedBooks.isEmpty {
                    self.statusText = "已搜 \(self.completedCount) 个书源，暂未命中。"
                } else {
                    self.statusText = "已搜 \(self.completedCount) 个书源，聚合 \(self.aggregatedBooks.count) 本（共 \(self.rawHitCount) 个源命中）"
                }
            }
        }
    }

    // MARK: - Aggregation & 5-Tier Relevance Ranking

    private func mergeAndRank(_ incoming: [SearchBookResult], normalizedKeyword: String) {
        var books = aggregatedBooks

        for item in incoming {
            let normTitle = Self.normalizeKey(item.title)
            guard !normTitle.isEmpty else { continue }
            let cleanAuthor = Self.cleanAuthor(item.author)
            let normAuthor = Self.normalizeKey(cleanAuthor ?? "")

            // Find matching existing group: exact (title + author), or title-only merge when one side lacks author
            let targetIndex: Int?
            if !normAuthor.isEmpty {
                targetIndex = books.firstIndex { b in
                    b.normalizedTitle == normTitle && (b.normalizedAuthor == normAuthor || b.normalizedAuthor.isEmpty)
                }
            } else {
                targetIndex = books.firstIndex { b in
                    b.normalizedTitle == normTitle
                }
            }

            if let idx = targetIndex {
                var group = books[idx]
                if !group.variants.contains(where: { $0.id == item.id }) {
                    group.variants.append(item)
                    group.variants.sort(by: Self.isBetterVariant)
                }
                if group.normalizedAuthor.isEmpty && !normAuthor.isEmpty {
                    group.normalizedAuthor = normAuthor
                    group.author = cleanAuthor
                } else if (group.author ?? "").isEmpty, let a = cleanAuthor {
                    group.author = a
                }
                if (group.coverUrl ?? "").isEmpty, let c = item.coverUrl, !c.isEmpty {
                    group.coverUrl = c
                }
                if let newIntro = item.intro, newIntro.count > (group.intro?.count ?? 0) {
                    group.intro = newIntro
                }
                if (group.latestChapter ?? "").isEmpty, let l = item.latestChapter, !l.isEmpty {
                    group.latestChapter = l
                }
                group.matchTier = max(group.matchTier, Self.computeMatchTier(normTitle: normTitle, normAuthor: group.normalizedAuthor, normKeyword: normalizedKeyword))
                books[idx] = group
            } else {
                let tier = Self.computeMatchTier(normTitle: normTitle, normAuthor: normAuthor, normKeyword: normalizedKeyword)
                let group = AggregatedSearchBook(
                    id: "\(normTitle)|\(normAuthor.isEmpty ? item.id : normAuthor)",
                    normalizedTitle: normTitle,
                    normalizedAuthor: normAuthor,
                    title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
                    author: cleanAuthor,
                    coverUrl: item.coverUrl,
                    intro: item.intro,
                    latestChapter: item.latestChapter,
                    variants: [item],
                    matchTier: tier
                )
                books.append(group)
            }
        }

        // Rank: Match Tier -> Source Count -> Metadata Completeness -> Source Weight -> Fastest Response
        books.sort { lhs, rhs in
            if lhs.matchTier != rhs.matchTier { return lhs.matchTier > rhs.matchTier }
            if lhs.variants.count != rhs.variants.count { return lhs.variants.count > rhs.variants.count }
            if lhs.metadataScore != rhs.metadataScore { return lhs.metadataScore > rhs.metadataScore }
            if lhs.maxWeight != rhs.maxWeight { return lhs.maxWeight > rhs.maxWeight }
            return lhs.fastestResponseMs < rhs.fastestResponseMs
        }

        aggregatedBooks = books
    }

    private static func isBetterVariant(_ lhs: SearchBookResult, _ rhs: SearchBookResult) -> Bool {
        let lhsMeta = (lhs.latestChapter?.isEmpty == false ? 2 : 0) + (lhs.coverUrl?.isEmpty == false ? 1 : 0)
        let rhsMeta = (rhs.latestChapter?.isEmpty == false ? 2 : 0) + (rhs.coverUrl?.isEmpty == false ? 1 : 0)
        if lhsMeta != rhsMeta { return lhsMeta > rhsMeta }
        if lhs.sourceWeight != rhs.sourceWeight { return lhs.sourceWeight > rhs.sourceWeight }
        let lt = lhs.responseTimeMs > 0 ? lhs.responseTimeMs : 9999
        let rt = rhs.responseTimeMs > 0 ? rhs.responseTimeMs : 9999
        return lt < rt
    }

    /// 5-tier relevance score (Simplified/Traditional Chinese normalized).
    private static func computeMatchTier(normTitle: String, normAuthor: String, normKeyword: String) -> Int {
        guard !normKeyword.isEmpty else { return 1 }
        if normTitle == normKeyword { return 5 }
        if normTitle.hasPrefix(normKeyword) { return 4 }
        if normTitle.contains(normKeyword) { return 3 }
        if !normAuthor.isEmpty && (normAuthor == normKeyword || normAuthor.contains(normKeyword)) { return 2 }
        return 1
    }

    private static func normalizeKey(_ raw: String) -> String {
        let simplified = TextCleaner.convertTraditionalToSimplified(raw).lowercased()
        let stripped = simplified.replacingOccurrences(
            of: #"[\s《》〈〉「」『』【】\[\]()（）:：\-—_·.,，。!?！？/\\]+"#,
            with: "",
            options: .regularExpression
        )
        return stripped
    }

    private static func cleanAuthor(_ raw: String?) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        s = s.replacingOccurrences(of: #"^(作者|作\s*者|著|Author)\s*[:：]\s*"#, with: "", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private func openSearchResult(_ item: SearchBookResult, aggregated: AggregatedSearchBook) {
        let now = Date().timeIntervalSince1970
        let bestAuthor = item.author ?? aggregated.author
        let bestCover = item.coverUrl ?? aggregated.coverUrl
        let bestIntro = item.intro ?? aggregated.intro

        if var existing = try? container.bookRepo.findBook(sourceId: item.sourceId, bookUrl: item.bookUrl) {
            existing.lastReadAt = now
            if (existing.author ?? "").isEmpty { existing.author = bestAuthor }
            if (existing.coverUrl ?? "").isEmpty { existing.coverUrl = bestCover }
            if (existing.intro ?? "").isEmpty { existing.intro = bestIntro }
            try? container.bookRepo.saveBook(existing)
            container.openReader(book: existing, candidateSources: aggregated.variants)
            return
        }

        // Check if a same-title book already exists on the bookshelf from another source
        if let duplicate = try? container.bookRepo.findDuplicateBookOnBookshelf(
            title: item.title,
            author: bestAuthor,
            excludingSourceId: item.sourceId,
            excludingBookUrl: item.bookUrl
        ) {
            let existingSourceName = (try? container.sourceRepo.fetchSource(id: duplicate.sourceId))?.name
                ?? URL(string: duplicate.bookUrl)?.host
                ?? "原书源"
            duplicatePrompt = DuplicateBookPrompt(
                existingBook: duplicate,
                existingSourceName: existingSourceName,
                candidate: item,
                aggregated: aggregated
            )
            return
        }

        createAndOpenBook(item, aggregated: aggregated)
    }

    private func createAndOpenBook(_ item: SearchBookResult, aggregated: AggregatedSearchBook) {
        let now = Date().timeIntervalSince1970
        let bestAuthor = item.author ?? aggregated.author
        let bestCover = item.coverUrl ?? aggregated.coverUrl
        let bestIntro = item.intro ?? aggregated.intro

        let created = BookRecord(
            id: UUID().uuidString,
            sourceId: item.sourceId,
            bookUrl: item.bookUrl,
            tocUrl: nil,
            title: item.title,
            author: bestAuthor,
            coverUrl: bestCover,
            intro: bestIntro,
            inBookshelf: false,
            isPinned: false,
            totalChapters: 0,
            latestChapterTitle: item.latestChapter ?? aggregated.latestChapter,
            lastReadAt: now,
            createdAt: now,
            updatedAt: now,
            deletedAt: nil,
            latestChapterAt: now
        )
        try? container.bookRepo.saveBook(created)
        container.openReader(book: created, candidateSources: aggregated.variants)
    }
}

// Covers are rendered by the shared BookCoverThumbnail (Features/Shared/BookCoverArt.swift).
