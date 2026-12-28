import SwiftUI

struct ChangeSourceSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    let book: BookRecord
    let currentSourceId: String
    let currentSourceName: String
    let initialVariants: [SearchBookResult]
    let theme: ReaderTheme
    let onSelectVariant: (SearchBookResult, [SearchBookResult]) -> Void

    enum ProbeState: Equatable {
        case idle
        case probing
        case ok(chapters: Int, ms: Int)
        case failed(String)
    }

    @State private var variants: [SearchBookResult] = []
    @State private var probeStates: [String: ProbeState] = [:]
    @State private var pendingChallenges: [PendingSourceChallenge] = []
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var isSearching = false
    @State private var completedCount = 0
    @State private var totalCount = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var webViewSearchTask: Task<Void, Never>?
    @State private var probeTask: Task<Void, Never>?
    @State private var enableT2S = TypographyConfig.load().enableT2S

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if isSearching {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在搜索可用书源（\(completedCount)/\(totalCount)）· 已发现 \(variants.count) 个")
                                .font(.caption)
                                .foregroundStyle(theme.hudSecondaryTextColor)
                                .monospacedDigit()
                            Spacer()
                            Button("停止") {
                                stopAllTasks()
                            }
                            .font(.caption.weight(.semibold))
                        }
                        ProgressView(value: Double(completedCount), total: Double(max(1, totalCount)))
                            .tint(theme.hudAccentColor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(theme.hudPillBackground)
                }

                List {
                    if !pendingChallenges.isEmpty {
                        ForEach(pendingChallenges) { item in
                            HStack(spacing: 10) {
                                Image(systemName: "shield.lefthalf.filled")
                                    .foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("「\(item.source.name)」触发人机验证")
                                        .font(.footnote.weight(.medium))
                                        .foregroundStyle(theme.hudPrimaryTextColor)
                                        .lineLimit(1)
                                    Text("完成验证后自动重新搜索该源")
                                        .font(.caption2)
                                        .foregroundStyle(theme.hudSecondaryTextColor)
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
                            .listRowBackground(theme.hudSurfaceColor)
                        }
                    }

                    if variants.isEmpty && !isSearching {
                        ContentUnavailableView(
                            "暂无其他候选书源",
                            systemImage: "arrow.triangle.2.circlepath",
                            description: Text("点击右上角「搜源」可全网搜索《\(display(book.title))》的其他可用书源。")
                        )
                        .listRowBackground(theme.hudSurfaceColor)
                    } else {
                        ForEach(variants) { variant in
                            let isCurrent = variant.sourceId == currentSourceId && variant.bookUrl == book.bookUrl
                            let probe = probeStates[variant.id] ?? .idle

                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Text(variant.sourceName)
                                            .font(.system(size: 15.5, weight: .semibold))
                                            .foregroundStyle(isCurrent ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                            .lineLimit(1)

                                        if isCurrent {
                                            Text("当前")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(theme.hudAccentColor, in: Capsule())
                                        }

                                        Spacer(minLength: 4)

                                        statusBadge(for: variant, probe: probe)
                                    }

                                    if let latest = variant.latestChapter, !latest.isEmpty {
                                        Text("最新：\(display(latest))")
                                            .font(.caption)
                                            .foregroundStyle(theme.hudSecondaryTextColor)
                                            .lineLimit(1)
                                    }

                                    HStack(spacing: 8) {
                                        if let author = variant.author, !author.isEmpty {
                                            Text(display(author))
                                        }
                                        Text(URL(string: variant.bookUrl)?.host ?? variant.bookUrl)
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(theme.hudSecondaryTextColor.opacity(0.75))
                                    .lineLimit(1)
                                }

                                Button {
                                    Task { await probeSingle(variant) }
                                } label: {
                                    switch probe {
                                    case .probing:
                                        ProgressView().controlSize(.mini)
                                            .frame(width: 44, height: 28)
                                    default:
                                        Text("验源")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(theme.hudPrimaryTextColor)
                                            .frame(width: 44, height: 28)
                                            .background(theme.hudPillBackground, in: Capsule())
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                stopAllTasks()
                                onSelectVariant(variant, variants)
                            }
                            .listRowBackground(theme.hudSurfaceColor)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(theme.hudSurfaceColor)
            }
            .navigationTitle("换源 · \(display(book.title))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        stopAllTasks()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if !variants.isEmpty {
                            Button("批量验源") {
                                startBatchProbe()
                            }
                            .font(.subheadline)
                            .disabled(isSearching)
                        }
                        Button("搜源") {
                            startSourceSearch()
                        }
                        .font(.subheadline.weight(.semibold))
                        .disabled(isSearching)
                    }
                }
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
        .onAppear {
            enableT2S = TypographyConfig.load().enableT2S
            seedInitialVariants()
            // Automatically search more sources if we only have the current one
            if variants.count <= 2 {
                startSourceSearch()
            }
        }
        .onDisappear {
            stopAllTasks()
        }
        .sheet(item: $activeChallenge) { item in
            ChallengeVerificationSheet(url: item.challengeURL) {
                pendingChallenges.removeAll(where: { $0.id == item.id })
                retryVerifiedSource(item.source)
            }
        }
    }

    @ViewBuilder
    private func statusBadge(for variant: SearchBookResult, probe: ProbeState) -> some View {
        switch probe {
        case .idle:
            if variant.responseTimeMs > 0 {
                Text("\(variant.responseTimeMs)ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(variant.responseTimeMs < 1200 ? .green : (variant.responseTimeMs < 2500 ? .orange : .secondary))
            }
        case .probing:
            Text("验证中…")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .ok(let chapters, let ms):
            Text("✓ \(chapters)章 · \(ms)ms")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.green)
        case .failed(let reason):
            Text("× \(reason)")
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }

    private func display(_ raw: String) -> String {
        enableT2S ? TextCleaner.convertTraditionalToSimplified(raw) : raw
    }

    private func seedInitialVariants() {
        var list = initialVariants
        if !list.contains(where: { $0.sourceId == currentSourceId && $0.bookUrl == book.bookUrl }) {
            let current = SearchBookResult(
                sourceId: currentSourceId,
                sourceName: currentSourceName,
                title: book.title,
                author: book.author,
                bookUrl: book.bookUrl,
                coverUrl: book.coverUrl,
                intro: book.intro,
                latestChapter: book.latestChapterTitle,
                sourceWeight: 100,
                responseTimeMs: 0
            )
            list.insert(current, at: 0)
        }
        variants = sortVariants(list)
    }

    private func stopAllTasks() {
        searchTask?.cancel()
        searchTask = nil
        webViewSearchTask?.cancel()
        webViewSearchTask = nil
        probeTask?.cancel()
        probeTask = nil
        isSearching = false
    }

    private func startSourceSearch() {
        stopAllTasks()
        pendingChallenges = []
        let keyword = TextCleaner.convertTraditionalToSimplified(book.title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }

        let targetNormTitle = normalizeKey(book.title)
        let targetNormAuthor = normalizeKey(book.author ?? "")

        let enabledWithSearch = ((try? container.sourceRepo.fetchEnabledSources()) ?? []).filter { src in
            guard let searchUrl = src.decodedLegadoSource()?.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !searchUrl.isEmpty else { return false }
            return !searchUrl.hasPrefix("@js:") && !searchUrl.hasPrefix("<js>") && !searchUrl.hasPrefix("data:")
        }
        let webViewSources = Array(enabledWithSearch.filter { $0.preferWebView || ($0.decodedLegadoSource()?.searchUrl?.contains("\"webView\"") == true) }.prefix(8))
        let httpSources = Array(enabledWithSearch.filter { !$0.preferWebView && !($0.decodedLegadoSource()?.searchUrl?.contains("\"webView\"") == true) }.prefix(120))
        guard !httpSources.isEmpty || !webViewSources.isEmpty else { return }

        completedCount = 0
        totalCount = httpSources.count + webViewSources.count
        isSearching = true

        let contentService = container.contentService
        let existingIds = Set(variants.map(\.id))

        if !webViewSources.isEmpty {
            webViewSearchTask = Task {
                for src in webViewSources {
                    if Task.isCancelled { break }
                    do {
                        let hits = try await contentService.search(keyword: keyword, sourceRecord: src)
                        completedCount += 1
                        appendMatchedVariants(hits, targetNormTitle: targetNormTitle, targetNormAuthor: targetNormAuthor)
                    } catch FetchError.cloudflareChallenge(let url) {
                        completedCount += 1
                        let item = PendingSourceChallenge(source: src, challengeURL: url)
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

        guard !httpSources.isEmpty else { return }
        searchTask = Task.detached(priority: .userInitiated) {
            let maxConcurrency = 16
            var nextIdx = 0
            var seenIds = existingIds

            enum SingleOutcome: Sendable {
                case hits([SearchBookResult])
                case challenge(BookSourceRecord, URL)
                case empty
            }

            await withTaskGroup(of: SingleOutcome.self) { group in
                let initial = min(maxConcurrency, httpSources.count)
                while nextIdx < initial {
                    let src = httpSources[nextIdx]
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
                        let filtered = batch.filter { item in
                            guard !seenIds.contains(item.id) else { return false }
                            seenIds.insert(item.id)
                            return true
                        }
                        await MainActor.run {
                            self.completedCount += 1
                            self.appendMatchedVariants(filtered, targetNormTitle: targetNormTitle, targetNormAuthor: targetNormAuthor)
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

                    if nextIdx < httpSources.count && !Task.isCancelled {
                        let src = httpSources[nextIdx]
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
            }
        }
    }

    private func retryVerifiedSource(_ source: BookSourceRecord) {
        let keyword = TextCleaner.convertTraditionalToSimplified(book.title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        let targetNormTitle = normalizeKey(book.title)
        let targetNormAuthor = normalizeKey(book.author ?? "")
        let contentService = container.contentService

        Task {
            do {
                let hits = try await contentService.search(keyword: keyword, sourceRecord: source, forceWebView: true)
                appendMatchedVariants(hits, targetNormTitle: targetNormTitle, targetNormAuthor: targetNormAuthor)
                // Re-probe the just-verified source via the shared WebView session so its TOC/latency badge turns green.
                if let idx = variants.firstIndex(where: { $0.sourceId == source.id }) {
                    probeStates[variants[idx].id] = .idle
                    await probeSingle(variants[idx], forceWebView: true)
                }
            } catch FetchError.cloudflareChallenge(let url) {
                let item = PendingSourceChallenge(source: source, challengeURL: url)
                if !pendingChallenges.contains(where: { $0.id == item.id }) {
                    pendingChallenges.append(item)
                }
            } catch {
                // Ignore transient errors
            }
        }
    }

    private func appendMatchedVariants(_ batch: [SearchBookResult], targetNormTitle: String, targetNormAuthor: String) {
        let existingIds = Set(variants.map(\.id))
        let matched = batch.filter { item in
            guard !existingIds.contains(item.id) else { return false }
            let normT = Self.normalizeKeyStatic(item.title)
            guard normT == targetNormTitle else { return false }
            if !targetNormAuthor.isEmpty {
                let normA = Self.normalizeKeyStatic(item.author ?? "")
                if !normA.isEmpty && normA != targetNormAuthor {
                    return false
                }
            }
            return true
        }
        if !matched.isEmpty {
            var merged = variants
            merged.append(contentsOf: matched)
            variants = sortVariants(merged)
        }
    }

    /// Probes top 10 candidate sources concurrently (checks real TOC count + response time) so user immediately sees which sources work best.
    private func startBatchProbe() {
        probeTask?.cancel()
        let targets = Array(variants.prefix(12))
        probeTask = Task {
            for variant in targets {
                if Task.isCancelled { break }
                if case .ok = probeStates[variant.id] { continue }
                await probeSingle(variant)
            }
        }
    }

    private func probeSingle(_ variant: SearchBookResult, forceWebView: Bool = false) async {
        probeStates[variant.id] = .probing
        let started = Date()
        let source = try? container.sourceRepo.fetchSource(id: variant.sourceId)
        do {
            let result = try await container.contentService.fetchBookInfoAndToc(
                bookUrl: variant.bookUrl,
                tocUrl: nil,
                sampleChapterUrl: nil,
                sourceRecord: source,
                includeToc: true,
                forceWebView: forceWebView
            )
            let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
            if result.chapters.isEmpty {
                probeStates[variant.id] = .failed("无目录")
            } else {
                probeStates[variant.id] = .ok(chapters: result.chapters.count, ms: ms)
                // Update latest chapter from live TOC and re-rank working sources to the top
                if let idx = variants.firstIndex(where: { $0.id == variant.id }) {
                    var updated = variants[idx]
                    updated.latestChapter = result.chapters.last?.title ?? updated.latestChapter
                    updated.responseTimeMs = ms
                    variants[idx] = updated
                    variants = sortVariants(variants)
                }
            }
        } catch FetchError.blocked {
            probeStates[variant.id] = .failed("已封禁")
        } catch FetchError.cloudflareChallenge(let challengeURL) {
            probeStates[variant.id] = .failed("需过CF盾")
            if let src = source {
                let item = PendingSourceChallenge(source: src, challengeURL: challengeURL)
                if !pendingChallenges.contains(where: { $0.id == item.id }) {
                    pendingChallenges.append(item)
                }
            }
        } catch {
            probeStates[variant.id] = .failed("不可用")
        }
    }

    private func sortVariants(_ list: [SearchBookResult]) -> [SearchBookResult] {
        list.sorted { lhs, rhs in
            let lhsCur = (lhs.sourceId == currentSourceId && lhs.bookUrl == book.bookUrl)
            let rhsCur = (rhs.sourceId == currentSourceId && rhs.bookUrl == book.bookUrl)
            if lhsCur != rhsCur { return lhsCur }

            let lhsRank = probeRank(probeStates[lhs.id])
            let rhsRank = probeRank(probeStates[rhs.id])
            if lhsRank != rhsRank { return lhsRank > rhsRank }

            if case .ok(let lCh, let lMs) = probeStates[lhs.id],
               case .ok(let rCh, let rMs) = probeStates[rhs.id] {
                if lCh != rCh { return lCh > rCh }
                return lMs < rMs
            }

            let lhsHasLatest = !(lhs.latestChapter ?? "").isEmpty
            let rhsHasLatest = !(rhs.latestChapter ?? "").isEmpty
            if lhsHasLatest != rhsHasLatest { return lhsHasLatest }

            let lt = lhs.responseTimeMs > 0 ? lhs.responseTimeMs : 9999
            let rt = rhs.responseTimeMs > 0 ? rhs.responseTimeMs : 9999
            return lt < rt
        }
    }

    private func probeRank(_ state: ProbeState?) -> Int {
        switch state {
        case .ok: return 3
        case .idle, .probing, .none: return 2
        case .failed: return 1
        }
    }

    private func normalizeKey(_ raw: String) -> String {
        Self.normalizeKeyStatic(raw)
    }

    private static func normalizeKeyStatic(_ raw: String) -> String {
        TextCleaner.convertTraditionalToSimplified(raw)
            .lowercased()
            .replacingOccurrences(
                of: #"[\s《》〈〉「」『』【】\[\]()（）:：\-—_·.,，。!?！？/\\]+"#,
                with: "",
                options: .regularExpression
            )
    }
}
