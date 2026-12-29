import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Models & Diagnostics

enum SourceCategory: Hashable {
    case all
    case enabled
    case ok
    case challenge
    case failed
    case disabled
    case group(String)
    case ungrouped

    var title: String {
        switch self {
        case .all: return "全部书源"
        case .enabled: return "已启用"
        case .ok: return "可用"
        case .challenge: return "需验证"
        case .failed: return "失效"
        case .disabled: return "已禁用"
        case .group(let name): return name
        case .ungrouped: return "未分组"
        }
    }

    var defaultSortMode: SourceSortMode {
        switch self {
        case .ok: return .testedFastest
        default: return .defaultOrder
        }
    }
}

enum SourceChannelFilter: String, CaseIterable, Identifiable {
    case all = "全部通道"
    case http = "仅 HTTP"
    case webView = "仅 WebView"

    var id: String { rawValue }
}

enum SourceSortMode: String, CaseIterable, Identifiable {
    case defaultOrder = "默认顺序"
    case testedFastest = "速度最快优先"
    case weightDesc = "权重从高到低"
    case nameAsc = "名称 A-Z"

    var id: String { rawValue }
}

struct BatchTestSummary: Equatable {
    var targetLabel: String
    var ok: Int
    var challenge: Int
    var failed: Int
}

/// Appends batch-test diagnostics to Documents/batch-test.log so we can read the
/// memory trend and the last in-flight source even if the process is killed
/// without a crash report.
enum BatchTestDiagnostics {
    static let logFileURL: URL? = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("batch-test.log")
    }()

    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint) / 1_048_576
    }

    static func log(_ line: String) {
        #if DEBUG
        guard let url = logFileURL else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = "\(stamp) mem=\(footprintMB())MB \(line)\n".data(using: .utf8)
        guard let data else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
        #endif
    }
}

enum SourceTestResult: Equatable {
    case testing
    case ok(hits: Int?, chapters: Int?, ms: Int)
    case challenge(URL)
    case failed(String)

    var isPassed: Bool {
        if case .ok = self { return true }
        return false
    }

    var isChallenge: Bool {
        if case .challenge = self { return true }
        return false
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    var latencyMs: Int? {
        if case .ok(_, _, let ms) = self { return ms }
        return nil
    }

    var sortRank: Int {
        switch self {
        case .ok: return 0
        case .challenge: return 1
        case .testing: return 2
        case .failed: return 4
        }
    }

    func persistedUpdate(for id: String, testedAt: Double) -> SourceRepository.SourceTestOutcomeUpdate? {
        switch self {
        case .testing:
            return nil
        case .ok(_, _, let ms):
            return .init(id: id, status: .ok, latencyMs: ms, error: nil, testedAt: testedAt)
        case .challenge(let url):
            return .init(id: id, status: .challenge, latencyMs: nil, error: url.absoluteString, testedAt: testedAt)
        case .failed(let reason):
            return .init(id: id, status: .failed, latencyMs: nil, error: reason, testedAt: testedAt)
        }
    }
}

// MARK: - Shared Store (persists state across overview & detail navigation)

@MainActor
@Observable
final class SourcesStore {
    private static let testKeywordKey = "novel_reader.source_test_keyword"

    var sources: [BookSourceRecord] = []
    var replaceRuleCount: Int = 0
    /// In-memory overlay for active `.testing` spinners, single-test chapter counts,
    /// and live batch updates before/after SQLite flush.
    var liveResults: [String: SourceTestResult] = [:]

    var testKeyword: String {
        didSet {
            UserDefaults.standard.set(testKeyword, forKey: Self.testKeywordKey)
        }
    }

    // Batch testing state
    var isBatchTesting = false
    var batchTargetLabel = ""
    var batchCompleted = 0
    var batchTotal = 0
    var batchLivePassed = 0
    var batchLiveFailed = 0
    var batchSummary: BatchTestSummary?

    @ObservationIgnored private var batchGeneration = 0
    @ObservationIgnored private var batchTestTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundObserver: NSObjectProtocol?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.testKeywordKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.testKeyword = (saved?.isEmpty == false) ? saved! : "凡人"
        self.backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isBatchTesting else { return }
                self.stopBatchTest()
            }
        }
    }

    func reload(container: AppContainer) {
        sources = (try? container.sourceRepo.fetchAllSources()) ?? []
        replaceRuleCount = (try? container.sourceRepo.fetchReplaceRules(enabledOnly: false).count) ?? 0
    }

    func effectiveResult(for src: BookSourceRecord) -> SourceTestResult? {
        if let live = liveResults[src.id] {
            return live
        }
        guard let status = src.persistedTestStatus else { return nil }
        switch status {
        case .ok:
            return .ok(hits: nil, chapters: nil, ms: src.lastTestMs ?? 0)
        case .challenge:
            let raw = src.lastTestError ?? src.sourceUrl
            let url = URL(string: raw) ?? URL(string: src.sourceUrl) ?? URL(string: "https://example.com")!
            return .challenge(url)
        case .failed:
            return .failed(src.lastTestError ?? "测试失败")
        }
    }

    func sources(in category: SourceCategory) -> [BookSourceRecord] {
        switch category {
        case .all:
            return sources
        case .enabled:
            return sources.filter(\.enabled)
        case .ok:
            return sources.filter { effectiveResult(for: $0)?.isPassed == true }
        case .challenge:
            return sources.filter { effectiveResult(for: $0)?.isChallenge == true }
        case .failed:
            return sources.filter { effectiveResult(for: $0)?.isFailed == true }
        case .disabled:
            return sources.filter { !$0.enabled }
        case .group(let name):
            return sources.filter { $0.groupTags.contains(name) }
        case .ungrouped:
            return sources.filter { $0.groupTags.isEmpty }
        }
    }

    func count(in category: SourceCategory) -> Int {
        sources(in: category).count
    }

    var failedIds: [String] {
        sources.compactMap { effectiveResult(for: $0)?.isFailed == true ? $0.id : nil }
    }

    var hasAnyTestResult: Bool {
        sources.contains { effectiveResult(for: $0) != nil }
    }

    var groupBuckets: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for src in sources {
            for tag in src.groupTags {
                counts[tag, default: 0] += 1
            }
        }
        return counts
            .map { (name: $0.key, count: $0.value) }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            }
    }

    var ungroupedCount: Int {
        sources.filter { $0.groupTags.isEmpty }.count
    }

    func matchingSearch(_ query: String, within pool: [BookSourceRecord]? = nil) -> [BookSourceRecord] {
        let base = pool ?? sources
        let kw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return base }
        return base.filter { src in
            src.name.localizedCaseInsensitiveContains(kw)
                || src.sourceUrl.localizedCaseInsensitiveContains(kw)
                || (src.groupName ?? "").localizedCaseInsensitiveContains(kw)
        }
    }

    func sort(_ list: [BookSourceRecord], by mode: SourceSortMode) -> [BookSourceRecord] {
        switch mode {
        case .defaultOrder:
            return list
        case .testedFastest:
            return list.sorted { lhs, rhs in
                let lr = effectiveResult(for: lhs)
                let rr = effectiveResult(for: rhs)
                let lRank = lr?.sortRank ?? 3
                let rRank = rr?.sortRank ?? 3
                if lRank != rRank { return lRank < rRank }
                if let lms = lr?.latencyMs, let rms = rr?.latencyMs, lms != rms {
                    return lms < rms
                }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            }
        case .weightDesc:
            return list.sorted { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            }
        case .nameAsc:
            return list.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        }
    }

    // MARK: - Mutations

    func setEnabled(id: String, enabled: Bool, container: AppContainer) {
        try? container.sourceRepo.setEnabled(id: id, enabled: enabled)
        reload(container: container)
    }

    func setEnabled(ids: [String], enabled: Bool, container: AppContainer) {
        guard !ids.isEmpty else { return }
        try? container.sourceRepo.setEnabled(ids: ids, enabled: enabled)
        reload(container: container)
    }

    func setPreferWebView(id: String, prefer: Bool, container: AppContainer) {
        try? container.sourceRepo.setPreferWebView(id: id, prefer: prefer)
        reload(container: container)
    }

    func deleteSources(ids: [String], container: AppContainer) {
        guard !ids.isEmpty else { return }
        try? container.sourceRepo.deleteSources(ids: ids)
        for id in ids {
            liveResults.removeValue(forKey: id)
        }
        reload(container: container)
    }

    func didEditSource(id: String, container: AppContainer) {
        liveResults.removeValue(forKey: id)
        reload(container: container)
    }

    // MARK: - Testing

    func stopBatchTest() {
        batchTestTask?.cancel()
        batchTestTask = nil
        isBatchTesting = false
    }

    func testSingleSource(_ src: BookSourceRecord, forceWebView: Bool, container: AppContainer) async {
        let kw = normalizedTestKeyword
        liveResults[src.id] = .testing
        let outcome = await Self.probeSource(
            src,
            keyword: kw,
            verifyToc: true,
            forceWebView: forceWebView,
            contentService: container.contentService
        )
        liveResults[src.id] = outcome
        if let update = outcome.persistedUpdate(for: src.id, testedAt: Date().timeIntervalSince1970) {
            try? container.sourceRepo.updateTestResult(update)
        }
        reload(container: container)
    }

    func startBatchTest(on targets: [BookSourceRecord], label: String, container: AppContainer) {
        stopBatchTest()
        guard !targets.isEmpty else { return }
        batchGeneration += 1

        let kw = normalizedTestKeyword
        let contentService = container.contentService
        let sourceRepo = container.sourceRepo

        batchSummary = nil
        batchTargetLabel = label
        batchTotal = targets.count
        batchCompleted = 0
        batchLivePassed = 0
        batchLiveFailed = 0
        isBatchTesting = true
        let generation = batchGeneration

        let httpTargets = targets.filter { !$0.preferWebView }
        let webTargets = targets.filter { $0.preferWebView }

        batchTestTask = Task.detached(priority: .userInitiated) {
            await MainActor.run {
                if let url = BatchTestDiagnostics.logFileURL { try? FileManager.default.removeItem(at: url) }
                BatchTestDiagnostics.log("batch start label=\(label) total=\(targets.count) http=\(httpTargets.count) web=\(webTargets.count)")
            }

            var pendingWrites: [SourceRepository.SourceTestOutcomeUpdate] = []
            pendingWrites.reserveCapacity(16)

            func flushWritesIfNeeded(force: Bool = false) {
                guard !pendingWrites.isEmpty, (force || pendingWrites.count >= 12) else { return }
                let batch = pendingWrites
                pendingWrites.removeAll(keepingCapacity: true)
                try? sourceRepo.updateTestResults(batch)
            }

            // 1. Moderated HTTP batch check (6 lanes to keep CPU/thermals low and prevent starving the cooperative pool)
            if !httpTargets.isEmpty {
                let maxConcurrency = 6
                var nextIdx = 0

                await withTaskGroup(of: (String, SourceTestResult).self) { group in
                    let initial = min(maxConcurrency, httpTargets.count)
                    while nextIdx < initial {
                        let src = httpTargets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            BatchTestDiagnostics.log("http begin \(src.name)")
                            let res = await Self.probeSourceWithTimeout(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService, timeoutSeconds: 12)
                            return (src.id, res)
                        }
                    }

                    for await (id, res) in group {
                        if Task.isCancelled { break }
                        let now = Date().timeIntervalSince1970
                        if let update = res.persistedUpdate(for: id, testedAt: now) {
                            pendingWrites.append(update)
                            flushWritesIfNeeded()
                        }
                        await MainActor.run {
                            self.liveResults[id] = res
                            self.batchCompleted += 1
                            if res.isPassed { self.batchLivePassed += 1 }
                            if res.isFailed { self.batchLiveFailed += 1 }
                            let name = self.sources.first { $0.id == id }?.name ?? "?"
                            BatchTestDiagnostics.log("http \(self.batchCompleted)/\(targets.count) [\(Self.resultKind(res))] \(name)")
                        }
                        if nextIdx < httpTargets.count && !Task.isCancelled {
                            let src = httpTargets[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                BatchTestDiagnostics.log("http begin \(src.name)")
                                let res = await Self.probeSourceWithTimeout(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService, timeoutSeconds: 12)
                                return (src.id, res)
                            }
                        }
                    }
                }
            }

            // 2. Serial WebView check (avoids tripping site rate limits)
            for src in webTargets {
                if Task.isCancelled { break }
                BatchTestDiagnostics.log("web begin \(src.name)")
                let res = await Self.probeSourceWithTimeout(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService, timeoutSeconds: 15)
                if let update = res.persistedUpdate(for: src.id, testedAt: Date().timeIntervalSince1970) {
                    pendingWrites.append(update)
                    flushWritesIfNeeded(force: true)
                }
                await MainActor.run {
                    self.liveResults[src.id] = res
                    self.batchCompleted += 1
                    if res.isPassed { self.batchLivePassed += 1 }
                    if res.isFailed { self.batchLiveFailed += 1 }
                    BatchTestDiagnostics.log("web \(self.batchCompleted)/\(targets.count) [\(Self.resultKind(res))] \(src.name)")
                }
            }

            flushWritesIfNeeded(force: true)
            BatchTestDiagnostics.log("batch done")

            await MainActor.run {
                guard self.batchGeneration == generation else { return }
                self.isBatchTesting = false
                self.reload(container: container)

                var summary = BatchTestSummary(targetLabel: label, ok: 0, challenge: 0, failed: 0)
                for src in targets {
                    switch self.effectiveResult(for: src) {
                    case .ok: summary.ok += 1
                    case .challenge: summary.challenge += 1
                    case .failed: summary.failed += 1
                    case .testing, .none: break
                    }
                }
                self.batchSummary = summary
            }
        }
    }

    private var normalizedTestKeyword: String {
        let trimmed = testKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "凡人" : trimmed
    }

    private static func resultKind(_ result: SourceTestResult) -> String {
        switch result {
        case .ok(_, _, let ms): return "ok \(ms)ms"
        case .challenge: return "challenge"
        case .failed(let reason): return "fail \(reason.prefix(40))"
        case .testing: return "testing"
        }
    }

    private static func probeSourceWithTimeout(
        _ src: BookSourceRecord,
        keyword: String,
        verifyToc: Bool,
        forceWebView: Bool,
        contentService: SourceContentService,
        timeoutSeconds: Double
    ) async -> SourceTestResult {
        await withTaskGroup(of: SourceTestResult.self) { group in
            group.addTask {
                await probeSource(
                    src,
                    keyword: keyword,
                    verifyToc: verifyToc,
                    forceWebView: forceWebView,
                    contentService: contentService
                )
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                return .failed("探测超时（>\(Int(timeoutSeconds))s）")
            }
            let first = await group.next() ?? .failed("探测超时")
            group.cancelAll()
            return first
        }
    }

    private static func probeSource(
        _ src: BookSourceRecord,
        keyword: String,
        verifyToc: Bool,
        forceWebView: Bool,
        contentService: SourceContentService
    ) async -> SourceTestResult {
        guard let legado = src.decodedLegadoSource(),
              let searchUrl = legado.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !searchUrl.isEmpty else {
            return .failed("未配置搜索规则")
        }
        let compat = BookSourceCompatibilityChecker.check(legado)
        if let blocking = compat.issues.first(where: { $0.severity == .error }) {
            return .failed(Self.shortBlockingReason(for: blocking))
        }

        // Prefer the source's own checkKeyWord (e.g. light-novel / romance / English sites that don't index "凡人").
        let sourceCheckWord = legado.ruleSearch?.checkKeyWord?
            .components(separatedBy: "::").first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let probeKeyword = (sourceCheckWord?.isEmpty == false) ? sourceCheckWord! : keyword

        let started = Date()
        let memBefore = BatchTestDiagnostics.footprintMB()
        func reportSpike(stage: String, hits: Int? = nil) {
            let delta = BatchTestDiagnostics.footprintMB() - memBefore
            if delta >= 40 {
                BatchTestDiagnostics.log("SPIKE \(stage) +\(delta)MB hits=\(hits.map(String.init) ?? "-") \(src.name)")
            }
        }
        do {
            let hits = try await contentService.search(keyword: probeKeyword, sourceRecord: src, forceWebView: forceWebView)
            reportSpike(stage: "search", hits: hits.count)
            let ms = max(1, Int(Date().timeIntervalSince(started) * 1000))
            guard let first = hits.first else {
                return .failed("搜索无结果（\(ms)ms）")
            }

            if verifyToc {
                let tocResult = try? await contentService.fetchBookInfoAndToc(
                    bookUrl: first.bookUrl,
                    tocUrl: nil,
                    sampleChapterUrl: nil,
                    sourceRecord: src,
                    includeToc: true
                )
                let totalMs = max(1, Int(Date().timeIntervalSince(started) * 1000))
                let chapterCount = tocResult?.chapters.count ?? 0
                if chapterCount == 0 {
                    return .failed("搜到 \(hits.count) 本但目录为空")
                }
                return .ok(hits: hits.count, chapters: chapterCount, ms: totalMs)
            }

            return .ok(hits: hits.count, chapters: nil, ms: ms)
        } catch FetchError.blocked {
            reportSpike(stage: "blocked")
            return .failed("已被网站封禁")
        } catch FetchError.cloudflareChallenge(let url) {
            return .challenge(url)
        } catch FetchError.httpStatus(let code) {
            reportSpike(stage: "http\(code)")
            return .failed("HTTP \(code)")
        } catch {
            reportSpike(stage: "error")
            return .failed(error.localizedDescription)
        }
    }

    private static func shortBlockingReason(for issue: BookSourceCompatibilityIssue) -> String {
        switch issue.code {
        case "unsupported_data_uri":
            return "暂不支持 data: 协议源"
        case "unsupported_java_reflection":
            return "\(issue.field) 依赖 Android 类"
        case "non_text_source":
            return "非文字小说源"
        case "no_entry_url":
            return "未配置搜索或发现地址"
        default:
            return issue.message
        }
    }
}

// MARK: - Level 1: Sources Overview (Notes / Mail Style)

struct SourcesView: View {
    @Environment(AppContainer.self) private var container
    @State private var store = SourcesStore()
    @State private var searchText = ""
    @State private var autoBatchStarted = false

    // Sheets & alerts
    @State private var showImportSheet = false
    @State private var showCreateSourceSheet = false
    @State private var editingSource: BookSourceRecord?
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var activeExploreSource: BookSourceRecord?
    @State private var activeLoginTarget: SourceLoginTarget?
    @State private var showTestKeywordAlert = false
    @State private var keywordDraft = ""
    @State private var showFailedCleanupDialog = false

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var globalSearchHits: [BookSourceRecord] {
        store.matchingSearch(trimmedSearch)
    }

    var body: some View {
        NavigationStack {
            List {
                if store.sources.isEmpty {
                    emptyStateSection
                } else if !trimmedSearch.isEmpty {
                    globalSearchSection
                } else {
                    overviewSections
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, prompt: "搜索书源名、分组或网址")
            .navigationTitle("书源")
            .navigationDestination(for: SourceCategory.self) { category in
                SourceCategoryListView(category: category, store: store)
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        if store.isBatchTesting {
                            store.stopBatchTest()
                        } else {
                            store.startBatchTest(on: store.sources, label: "全部书源", container: container)
                        }
                    } label: {
                        Image(systemName: store.isBatchTesting ? "stop.circle.fill" : "play.circle")
                            .foregroundStyle(store.isBatchTesting ? .red : .accentColor)
                    }
                    .disabled(!store.isBatchTesting && store.sources.isEmpty)
                    .accessibilityLabel(store.isBatchTesting ? "停止批量测试" : "批量测试全部书源")

                    Menu {
                        Button {
                            showImportSheet = true
                        } label: {
                            Label("导入 Legado 书源（链接 / 文件 / JSON）", systemImage: "square.and.arrow.down")
                        }

                        Button {
                            showCreateSourceSheet = true
                        } label: {
                            Label("新建空白书源", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加书源")
                }
            }
            .alert("设置测试关键词", isPresented: $showTestKeywordAlert) {
                TextField("例如：凡人 / 斗破 / 诡秘", text: $keywordDraft)
                Button("确定") {
                    let trimmed = keywordDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    store.testKeyword = trimmed.isEmpty ? "凡人" : trimmed
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("单源或批量测试书源时将使用该书名进行搜索校验。")
            }
            .confirmationDialog(
                "清理 \(store.failedIds.count) 个测试失效书源",
                isPresented: $showFailedCleanupDialog,
                titleVisibility: .visible
            ) {
                Button("禁用全部失效源（\(store.failedIds.count)）") {
                    store.setEnabled(ids: store.failedIds, enabled: false, container: container)
                    store.batchSummary = nil
                }
                Button("删除全部失效源（\(store.failedIds.count)）", role: .destructive) {
                    store.deleteSources(ids: store.failedIds, container: container)
                    store.batchSummary = nil
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $showImportSheet) {
                SourceImportSheet {
                    store.reload(container: container)
                }
            }
            .sheet(item: $editingSource) { src in
                SourceEditorSheet(source: src, defaultTestKeyword: store.testKeyword) {
                    store.didEditSource(id: src.id, container: container)
                }
            }
            .sheet(isPresented: $showCreateSourceSheet) {
                SourceEditorSheet(source: nil, defaultTestKeyword: store.testKeyword) {
                    store.reload(container: container)
                }
            }
            .sheet(item: $activeChallenge) { item in
                ChallengeVerificationSheet(url: item.challengeURL) {
                    Task { await store.testSingleSource(item.source, forceWebView: true, container: container) }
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
            .onAppear {
                store.reload(container: container)
                #if DEBUG
                if CommandLine.arguments.contains("--autobatch"), !autoBatchStarted, !store.sources.isEmpty {
                    autoBatchStarted = true
                    let targets = store.sources
                    Task { @MainActor in
                        store.startBatchTest(on: targets, label: "全部书源", container: container)
                    }
                }
                #endif
            }
            .onChange(of: container.sourcesRefreshToken) { _, _ in
                store.reload(container: container)
            }
        }
    }

    // MARK: - Overview Sections

    @ViewBuilder
    private var emptyStateSection: some View {
        Section {
            VStack(spacing: 16) {
                ContentUnavailableView(
                    "还没有导入书源",
                    systemImage: "square.stack.3d.up",
                    description: Text("导入 Legado 书源链接、JSON 文件，或直接新建空白书源。")
                )
                HStack(spacing: 12) {
                    Button {
                        showImportSheet = true
                    } label: {
                        Label("导入书源", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        showCreateSourceSheet = true
                    } label: {
                        Text("新建书源")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 24, leading: 16, bottom: 16, trailing: 16))
        }
    }

    @ViewBuilder
    private var globalSearchSection: some View {
        if globalSearchHits.isEmpty {
            ContentUnavailableView.search(text: searchText)
                .listRowBackground(Color.clear)
        } else {
            Section("找到 \(globalSearchHits.count) 个书源") {
                ForEach(globalSearchHits) { src in
                    SourceListRow(
                        source: src,
                        result: store.effectiveResult(for: src),
                        isSelecting: false,
                        isSelected: false,
                        onTap: { editingSource = src },
                        onToggleEnabled: {
                            store.setEnabled(id: src.id, enabled: !src.enabled, container: container)
                        },
                        onTest: {
                            Task { await store.testSingleSource(src, forceWebView: false, container: container) }
                        },
                        onToggleWebView: {
                            store.setPreferWebView(id: src.id, prefer: !src.preferWebView, container: container)
                        },
                        onDelete: {
                            store.deleteSources(ids: [src.id], container: container)
                        },
                        onChallenge: { url in
                            activeChallenge = PendingSourceChallenge(source: src, challengeURL: url)
                        },
                        onExplore: src.hasExplore ? { activeExploreSource = src } : nil,
                        onLogin: src.resolvedLoginURL.map { loginURL in
                            { activeLoginTarget = SourceLoginTarget(sourceName: src.name, loginURL: loginURL) }
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var overviewSections: some View {
        // 1. Live batch progress or completion summary
        if store.isBatchTesting {
            Section {
                BatchProgressRow(store: store)
            }
        } else if let summary = store.batchSummary {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: summary.failed == 0 ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(summary.failed == 0 ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(summary.targetLabel)测试完成")
                            .font(.subheadline.weight(.medium))
                        Text("可用 \(summary.ok) · 需验证 \(summary.challenge) · 失效 \(summary.failed)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 6)
                    if summary.failed > 0 && !store.failedIds.isEmpty {
                        Button("清理失效") {
                            showFailedCleanupDialog = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .buttonStyle(.plain)
                    }
                    Button {
                        store.batchSummary = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 2)
            }
        }

        // 2. Status smart lists
        let allCount = store.sources.count
        let enabledCount = store.count(in: .enabled)
        let okCount = store.count(in: .ok)
        let challengeCount = store.count(in: .challenge)
        let failedCount = store.count(in: .failed)
        let disabledCount = store.count(in: .disabled)

        Section {
            categoryRow(.all, icon: "square.stack.3d.up.fill", tint: .blue, count: allCount)
            categoryRow(.enabled, icon: "checkmark.circle.fill", tint: .teal, count: enabledCount)
            if okCount > 0 {
                categoryRow(.ok, icon: "bolt.fill", tint: .green, count: okCount)
            }
            if challengeCount > 0 {
                categoryRow(.challenge, icon: "shield.lefthalf.filled", tint: .orange, count: challengeCount)
            }
            if failedCount > 0 {
                categoryRow(.failed, icon: "exclamationmark.triangle.fill", tint: .red, count: failedCount)
            }
            if disabledCount > 0 {
                categoryRow(.disabled, icon: "pause.circle.fill", tint: .gray, count: disabledCount)
            }
        } header: {
            Text("状态")
        } footer: {
            if !store.hasAnyTestResult {
                Text("点右上角 ▶ 批量测试可用性，测试结果会自动保存。")
            }
        }

        // 3. Groups
        let buckets = store.groupBuckets
        if !buckets.isEmpty {
            Section("分组") {
                ForEach(buckets, id: \.name) { bucket in
                    categoryRow(.group(bucket.name), icon: "folder.fill", tint: .indigo, count: bucket.count)
                }
                if store.ungroupedCount > 0 {
                    categoryRow(.ungrouped, icon: "tray", tint: .secondary, count: store.ungroupedCount)
                }
            }
        }

        // 4. Utilities
        let exploreCount = store.sources.filter { $0.enabled && $0.hasExplore }.count
        Section("工具") {
            if exploreCount > 0 {
                NavigationLink {
                    ExploreSourcesDirectoryView(sources: store.sources)
                } label: {
                    HStack(spacing: 12) {
                        categoryIcon("safari.fill", tint: .orange)
                        Text("发现书库")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(exploreCount)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            NavigationLink {
                ReplaceRulesView()
            } label: {
                HStack(spacing: 12) {
                    categoryIcon("wand.and.stars", tint: .purple)
                    Text("净化替换规则")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("\(store.replaceRuleCount)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                keywordDraft = store.testKeyword
                showTestKeywordAlert = true
            } label: {
                HStack(spacing: 12) {
                    categoryIcon("text.magnifyingglass", tint: .gray)
                    Text("测试关键词")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(store.testKeyword)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func categoryRow(_ category: SourceCategory, icon: String, tint: Color, count: Int) -> some View {
        NavigationLink(value: category) {
            HStack(spacing: 12) {
                categoryIcon(icon, tint: tint)
                Text(category.title)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func categoryIcon(_ systemName: String, tint: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

// MARK: - Level 2: Clean Category Source List

private struct SourceCategoryListView: View {
    @Environment(AppContainer.self) private var container
    let category: SourceCategory
    let store: SourcesStore

    @State private var localSearchText = ""
    @State private var sortMode: SourceSortMode
    @State private var channelFilter: SourceChannelFilter = .all

    // Selection & actions
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var editingSource: BookSourceRecord?
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var activeExploreSource: BookSourceRecord?
    @State private var activeLoginTarget: SourceLoginTarget?
    @State private var confirmDeleteTitle = ""
    @State private var confirmDeleteIds: [String] = []
    @State private var showDeleteConfirm = false

    init(category: SourceCategory, store: SourcesStore) {
        self.category = category
        self.store = store
        _sortMode = State(initialValue: category.defaultSortMode)
    }

    private var hasCustomSortOrFilter: Bool {
        sortMode != category.defaultSortMode || channelFilter != .all
    }

    private var displayedSources: [BookSourceRecord] {
        var list = store.sources(in: category)

        switch channelFilter {
        case .all: break
        case .http: list = list.filter { !$0.preferWebView }
        case .webView: list = list.filter(\.preferWebView)
        }

        list = store.matchingSearch(localSearchText, within: list)
        return store.sort(list, by: sortMode)
    }

    private var activeFilterSummary: String {
        var parts: [String] = []
        if sortMode != category.defaultSortMode {
            parts.append(sortMode.rawValue)
        }
        if channelFilter != .all {
            parts.append(channelFilter.rawValue)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        List {
            if store.isBatchTesting {
                BatchProgressRow(store: store)
                    .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }

            if category == .failed, !displayedSources.isEmpty, !isSelecting {
                failedQuickActionsRow
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color(.secondarySystemBackground).opacity(0.65))
            }

            if hasCustomSortOrFilter {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(activeFilterSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("重置") {
                        sortMode = category.defaultSortMode
                        channelFilter = .all
                    }
                    .font(.caption.weight(.medium))
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color(.secondarySystemBackground).opacity(0.5))
            }

            if displayedSources.isEmpty {
                ContentUnavailableView(
                    localSearchText.isEmpty ? "此分类下暂无书源" : "没有匹配的书源",
                    systemImage: localSearchText.isEmpty ? "tray" : "magnifyingglass",
                    description: Text(localSearchText.isEmpty ? "返回上一页可查看其他状态或分组。" : "尝试更换关键词或重置筛选条件。")
                )
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .frame(maxWidth: .infinity, minHeight: 320)
            } else {
                ForEach(displayedSources) { src in
                    let isPicked = selectedIds.contains(src.id)
                    SourceListRow(
                        source: src,
                        result: store.effectiveResult(for: src),
                        isSelecting: isSelecting,
                        isSelected: isPicked,
                        onTap: {
                            if isSelecting {
                                if isPicked {
                                    selectedIds.remove(src.id)
                                } else {
                                    selectedIds.insert(src.id)
                                }
                            } else {
                                editingSource = src
                            }
                        },
                        onToggleEnabled: {
                            store.setEnabled(id: src.id, enabled: !src.enabled, container: container)
                        },
                        onTest: {
                            Task { await store.testSingleSource(src, forceWebView: false, container: container) }
                        },
                        onToggleWebView: {
                            store.setPreferWebView(id: src.id, prefer: !src.preferWebView, container: container)
                        },
                        onDelete: {
                            store.deleteSources(ids: [src.id], container: container)
                            selectedIds.remove(src.id)
                        },
                        onChallenge: { url in
                            activeChallenge = PendingSourceChallenge(source: src, challengeURL: url)
                        },
                        onExplore: src.hasExplore ? { activeExploreSource = src } : nil,
                        onLogin: src.resolvedLoginURL.map { loginURL in
                            { activeLoginTarget = SourceLoginTarget(sourceName: src.name, loginURL: loginURL) }
                        }
                    )
                }
            }
        }
        .listStyle(.plain)
        .searchable(text: $localSearchText, prompt: "筛选当前列表")
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.large)
        .navigationBarBackButtonHidden(isSelecting)
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isSelecting = false
                            selectedIds.removeAll()
                        }
                    }
                    .fontWeight(.semibold)
                }
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        if store.isBatchTesting {
                            store.stopBatchTest()
                        } else {
                            store.startBatchTest(on: displayedSources, label: category.title, container: container)
                        }
                    } label: {
                        Image(systemName: store.isBatchTesting ? "stop.circle.fill" : "play.circle")
                            .foregroundStyle(store.isBatchTesting ? .red : .accentColor)
                    }
                    .disabled(!store.isBatchTesting && displayedSources.isEmpty)
                    .accessibilityLabel(store.isBatchTesting ? "停止测试" : "测试当前列表")

                    Menu {
                        Picker("排序", selection: $sortMode) {
                            ForEach(SourceSortMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }

                        Divider()

                        Picker("通道", selection: $channelFilter) {
                            ForEach(SourceChannelFilter.allCases) { channel in
                                Text(channel.rawValue).tag(channel)
                            }
                        }
                    } label: {
                        Image(systemName: hasCustomSortOrFilter ? "line.3.horizontal.decrease.circle.fill" : "arrow.up.arrow.down.circle")
                    }
                    .accessibilityLabel("排序与通道筛选")

                    Button("选择") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isSelecting = true
                        }
                    }
                    .disabled(displayedSources.isEmpty)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                multiSelectBottomBar
            }
        }
        .confirmationDialog(confirmDeleteTitle, isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("确认删除（\(confirmDeleteIds.count) 个）", role: .destructive) {
                store.deleteSources(ids: confirmDeleteIds, container: container)
                for id in confirmDeleteIds { selectedIds.remove(id) }
                confirmDeleteIds = []
                if isSelecting && selectedIds.isEmpty {
                    isSelecting = false
                }
            }
            Button("取消", role: .cancel) {
                confirmDeleteIds = []
            }
        }
        .sheet(item: $editingSource) { src in
            SourceEditorSheet(source: src, defaultTestKeyword: store.testKeyword) {
                store.didEditSource(id: src.id, container: container)
            }
        }
        .sheet(item: $activeChallenge) { item in
            ChallengeVerificationSheet(url: item.challengeURL) {
                Task { await store.testSingleSource(item.source, forceWebView: true, container: container) }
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
    }

    private var failedQuickActionsRow: some View {
        let ids = displayedSources.map(\.id)
        let enabledFailedIds = displayedSources.filter(\.enabled).map(\.id)

        return HStack(spacing: 10) {
            Text("\(ids.count) 个失效源")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer()

            if !enabledFailedIds.isEmpty {
                Button("全部禁用") {
                    store.setEnabled(ids: enabledFailedIds, enabled: false, container: container)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            Button("全部删除", role: .destructive) {
                confirmDeleteTitle = "删除当前 \(ids.count) 个失效书源？"
                confirmDeleteIds = ids
                showDeleteConfirm = true
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.bordered)
            .tint(.red)
            .controlSize(.mini)
        }
    }

    private var multiSelectBottomBar: some View {
        let visibleIds = displayedSources.map(\.id)
        let allVisibleSelected = !visibleIds.isEmpty && visibleIds.allSatisfy { selectedIds.contains($0) }

        return HStack(spacing: 14) {
            Button(allVisibleSelected ? "取消全选" : "全选(\(visibleIds.count))") {
                if allVisibleSelected {
                    for id in visibleIds { selectedIds.remove(id) }
                } else {
                    for id in visibleIds { selectedIds.insert(id) }
                }
            }
            .font(.footnote.weight(.medium))

            Spacer()

            Button("启用") {
                store.setEnabled(ids: Array(selectedIds), enabled: true, container: container)
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty)

            Button("禁用") {
                store.setEnabled(ids: Array(selectedIds), enabled: false, container: container)
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty)

            Button("测试") {
                let picked = store.sources.filter { selectedIds.contains($0.id) }
                isSelecting = false
                selectedIds.removeAll()
                store.startBatchTest(on: picked, label: "选中 \(picked.count) 个书源", container: container)
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty || store.isBatchTesting)

            Button("删除(\(selectedIds.count))", role: .destructive) {
                confirmDeleteTitle = "确认删除选中的 \(selectedIds.count) 个书源？"
                confirmDeleteIds = Array(selectedIds)
                showDeleteConfirm = true
            }
            .font(.footnote.weight(.semibold))
            .disabled(selectedIds.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

// MARK: - Shared Row & Progress Components

private struct BatchProgressRow: View {
    let store: SourcesStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在测试\(store.batchTargetLabel) \(store.batchCompleted)/\(store.batchTotal) · 可用 \(store.batchLivePassed) · 失效 \(store.batchLiveFailed)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button("停止") {
                    store.stopBatchTest()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            ProgressView(value: Double(store.batchCompleted), total: Double(max(1, store.batchTotal)))
        }
        .padding(.vertical, 2)
    }
}

/// Strictly two-line source row with uniform height across every state.
/// No green iOS switch wall — enable/disable lives on leading full-swipe, context menu, multi-select, and editor.
private struct SourceListRow: View {
    let source: BookSourceRecord
    let result: SourceTestResult?
    let isSelecting: Bool
    let isSelected: Bool

    let onTap: () -> Void
    let onToggleEnabled: () -> Void
    let onTest: () -> Void
    let onToggleWebView: () -> Void
    let onDelete: () -> Void
    let onChallenge: (URL) -> Void
    var onExplore: (() -> Void)? = nil
    var onLogin: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            } else {
                statusDot
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(source.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(source.enabled ? Color.primary : Color.secondary)
                        .lineLimit(1)

                    if source.preferWebView {
                        Text("WV")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !isSelecting {
                trailingBadge
            }
        }
        .opacity(source.enabled ? 1.0 : 0.52)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .swipeActions(edge: .leading, allowsFullSwipe: !isSelecting) {
            if !isSelecting {
                Button(action: onToggleEnabled) {
                    Label(source.enabled ? "禁用" : "启用", systemImage: source.enabled ? "pause.circle" : "checkmark.circle")
                }
                .tint(source.enabled ? .orange : .blue)

                Button(action: onTest) {
                    Label("测试", systemImage: "play.circle")
                }
                .tint(.green)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: !isSelecting) {
            if !isSelecting {
                Button(role: .destructive, action: onDelete) {
                    Label("删除", systemImage: "trash")
                }
            }
        }
        .contextMenu {
            Button(action: onTap) {
                Label("编辑书源", systemImage: "pencil")
            }
            Button(action: onToggleEnabled) {
                Label(source.enabled ? "禁用此书源" : "启用此书源", systemImage: source.enabled ? "pause.circle" : "checkmark.circle")
            }
            Button(action: onTest) {
                Label("测试此书源", systemImage: "play.circle")
            }
            if let onExplore {
                Button(action: onExplore) {
                    Label("浏览发现页", systemImage: "safari")
                }
            }
            if let onLogin {
                Button(action: onLogin) {
                    Label("登录站点（获取 Cookie）", systemImage: "person.badge.key")
                }
            }
            Button(action: onToggleWebView) {
                Label(source.preferWebView ? "切换为 HTTP 模式" : "切换为 WebView 模式", systemImage: "network")
            }
            Button {
                UIPasteboard.general.string = source.rawJson
            } label: {
                Label("复制书源 JSON", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("删除书源", systemImage: "trash")
            }
        }
    }

    private var statusDot: some View {
        let color: Color = {
            if !source.enabled { return Color(.tertiaryLabel) }
            switch result {
            case .ok: return .green
            case .challenge: return .orange
            case .failed: return .red
            case .testing: return .accentColor.opacity(0.6)
            case .none: return Color(.quaternaryLabel)
            }
        }()

        return Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }

    private var subtitleText: String {
        switch result {
        case .failed(let reason):
            return reason
        case .ok(let hits, let chapters, _):
            if let hits, let chapters {
                return "搜到 \(hits) 本 · 目录 \(chapters) 章 · \(source.displayHost)"
            }
            return defaultSubtitle
        default:
            return defaultSubtitle
        }
    }

    private var defaultSubtitle: String {
        let tags = source.groupTags
        if !tags.isEmpty {
            return "\(tags.prefix(2).joined(separator: "/")) · \(source.displayHost)"
        }
        return source.displayHost
    }

    private var subtitleColor: Color {
        if case .failed = result, source.enabled {
            return .red.opacity(0.85)
        }
        return .secondary
    }

    @ViewBuilder
    private var trailingBadge: some View {
        switch result {
        case .testing:
            ProgressView().controlSize(.mini)
        case .challenge(let url):
            Button {
                onChallenge(url)
            } label: {
                Text("去验证")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        case .ok(_, _, let ms):
            if source.enabled {
                Text("\(ms)ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.green)
            } else {
                Text("已禁用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed:
            Text(source.enabled ? "失效" : "已禁用")
                .font(.caption)
                .foregroundStyle(source.enabled ? .red : .secondary)
        case .none:
            if !source.enabled {
                Text("已禁用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Import Sheet

private struct SourceImportSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    let onImported: () -> Void

    @State private var importURLText = ""
    @State private var importJSONText = ""
    @State private var skipUnsupported = true
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var showFileImporter = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("网络导入（支持 Legado 书源 JSON 订阅链接）")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("https://example.com/sources.json", text: $importURLText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(10)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("从文件导入（.json）", systemImage: "folder")
                        .font(.footnote.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)

                VStack(alignment: .leading, spacing: 6) {
                    Text("或直接粘贴书源 JSON / 链接（支持单个对象或大型数组）：")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)

                    TextEditor(text: $importJSONText)
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.3))
                        )
                }

                Toggle("自动跳过不兼容源（Android 反射 / 非文字）", isOn: $skipUnsupported)
                    .font(.footnote)

                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在下载并批量导入书源…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let msg = importMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(msg.hasPrefix("成功") ? .green : .red)
                }
            }
            .padding()
            .navigationTitle("导入 Legado 书源")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result {
                    Task { await importFromFile(url) }
                }
            }
            .onAppear {
                guard importURLText.isEmpty, importJSONText.isEmpty,
                      let clip = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !clip.isEmpty else { return }
                if clip.hasPrefix("http://") || clip.hasPrefix("https://") {
                    importURLText = clip
                } else if clip.contains("{") || clip.contains("[") {
                    importJSONText = clip
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("导入") {
                        Task { await runImport() }
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        isImporting
                            || (importURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && importJSONText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    )
                }
            }
        }
    }

    private func importFromFile(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let repo = container.sourceRepo
        let skipFlag = skipUnsupported
        do {
            let data = try Data(contentsOf: url)
            let report = try await Task.detached(priority: .userInitiated) {
                try repo.importLegadoData(data, skipUnsupported: skipFlag)
            }.value
            importMessage = Self.formatImportSummary(report)
            onImported()
            try? await Task.sleep(for: .milliseconds(1200))
            dismiss()
        } catch {
            importMessage = "文件导入失败：\(error.localizedDescription)"
        }
    }

    private func runImport() async {
        isImporting = true
        importMessage = nil
        defer { isImporting = false }

        let urlField = importURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonField = importJSONText.trimmingCharacters(in: .whitespacesAndNewlines)

        let candidateURLString: String?
        if !urlField.isEmpty {
            candidateURLString = urlField
        } else if (jsonField.hasPrefix("http://") || jsonField.hasPrefix("https://")) && !jsonField.contains("\n") {
            candidateURLString = jsonField
        } else {
            candidateURLString = nil
        }

        let repo = container.sourceRepo
        let skipFlag = skipUnsupported
        do {
            let report: SourceRepository.ImportReport
            if let urlStr = candidateURLString {
                guard let url = URL(string: urlStr) else {
                    importMessage = "导入失败：链接格式无效"
                    return
                }
                var req = URLRequest(url: url, timeoutInterval: 30)
                req.setValue(HTTPExecutor.defaultMobileUA, forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    importMessage = "下载失败：HTTP \(http.statusCode)"
                    return
                }
                report = try await Task.detached(priority: .userInitiated) {
                    try repo.importLegadoData(data, skipUnsupported: skipFlag)
                }.value
            } else {
                guard let data = jsonField.data(using: .utf8) else {
                    importMessage = "导入失败：文本编码无效"
                    return
                }
                report = try await Task.detached(priority: .userInitiated) {
                    try repo.importLegadoData(data, skipUnsupported: skipFlag)
                }.value
            }

            importMessage = Self.formatImportSummary(report)
            onImported()
            try? await Task.sleep(for: .milliseconds(1200))
            dismiss()
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private static func formatImportSummary(_ report: SourceRepository.ImportReport) -> String {
        var details: [String] = []
        if report.compatibleCount > 0 { details.append("兼容 \(report.compatibleCount)") }
        if report.partialCount > 0 { details.append("需登录/WV \(report.partialCount)") }
        if report.unsupportedCount > 0 { details.append("不兼容 \(report.unsupportedCount)") }
        if report.skippedUnsupported > 0 { details.append("已跳过不兼容 \(report.skippedUnsupported)") }
        if report.skipped > 0 { details.append("已跳过无效/非文字 \(report.skipped)") }
        let suffix = details.isEmpty ? "" : "（\(details.joined(separator: " · "))）"
        return "成功导入 \(report.imported) 个书源\(suffix)"
    }
}

struct ReplaceRulesView: View {
    @Environment(AppContainer.self) private var container
    @State private var rules: [ReplaceRuleRecord] = []
    @State private var searchText = ""

    @State private var editingRule: ReplaceRuleRecord?
    @State private var showCreateSheet = false

    @State private var showImportSheet = false
    @State private var importInput = ""
    @State private var importMessage: String?
    @State private var isImporting = false

    @State private var showDeleteAllConfirm = false
    @State private var toastMessage: String?

    private var filteredRules: [ReplaceRuleRecord] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return rules }
        return rules.filter { rule in
            rule.name.localizedCaseInsensitiveContains(kw)
                || rule.pattern.localizedCaseInsensitiveContains(kw)
                || rule.replacement.localizedCaseInsensitiveContains(kw)
                || (rule.scope ?? "").localizedCaseInsensitiveContains(kw)
        }
    }

    var body: some View {
        List {
            if let toastMessage {
                Section {
                    Label(toastMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
            }

            if filteredRules.isEmpty {
                ContentUnavailableView(
                    rules.isEmpty ? "暂无净化替换规则" : "没有匹配的规则",
                    systemImage: "wand.and.stars",
                    description: Text(rules.isEmpty ? "点右上角 + 新建规则，或从 ••• 导入 Legado 替换规则 JSON。" : "尝试更换搜索关键词。")
                )
            } else {
                ForEach(filteredRules) { rule in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(rule.name)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text(rule.isRegex ? "正则" : "文本")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background((rule.isRegex ? Color.purple : Color.blue).opacity(0.14), in: Capsule())
                                    .foregroundStyle(rule.isRegex ? .purple : .blue)
                            }

                            Text(rule.pattern)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)

                            HStack(spacing: 8) {
                                Text(rule.replacement.isEmpty ? "→ 删除匹配" : "→ \(rule.replacement)")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)

                                if let scope = rule.scope, !scope.isEmpty {
                                    Text("范围：\(scope)")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                }
                            }
                        }

                        Spacer()

                        Toggle("", isOn: Binding(
                            get: { rule.enabled },
                            set: { val in
                                var updated = rule
                                updated.enabled = val
                                try? container.sourceRepo.upsertReplaceRule(updated)
                                reload()
                            }
                        ))
                        .labelsHidden()
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        editingRule = rule
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            try? container.sourceRepo.deleteReplaceRule(id: rule.id)
                            reload()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button {
                            editingRule = rule
                        } label: {
                            Label("编辑规则", systemImage: "pencil")
                        }
                        Button {
                            var copy = rule
                            copy.id = UUID().uuidString
                            copy.name = "\(rule.name) 副本"
                            copy.orderIndex = rules.count
                            try? container.sourceRepo.upsertReplaceRule(copy)
                            reload()
                        } label: {
                            Label("复制一份", systemImage: "plus.square.on.square")
                        }
                        Button(role: .destructive) {
                            try? container.sourceRepo.deleteReplaceRule(id: rule.id)
                            reload()
                        } label: {
                            Label("删除规则", systemImage: "trash")
                        }
                    }
                }
                .onMove { from, to in
                    guard searchText.isEmpty else { return }
                    var reordered = rules
                    reordered.move(fromOffsets: from, toOffset: to)
                    rules = reordered
                    try? container.sourceRepo.updateReplaceRulesOrder(reordered)
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜索规则名、正则或作用范围")
        .navigationTitle("净化替换规则")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button {
                        importInput = ""
                        importMessage = nil
                        showImportSheet = true
                    } label: {
                        Label("导入 Legado 替换规则 JSON", systemImage: "square.and.arrow.down")
                    }

                    Button {
                        exportAllRulesToClipboard()
                    } label: {
                        Label("导出全部规则 JSON", systemImage: "doc.on.doc")
                    }
                    .disabled(rules.isEmpty)

                    if !rules.isEmpty {
                        Divider()
                        Button {
                            try? container.sourceRepo.setReplaceRulesEnabled(ids: rules.map(\.id), enabled: true)
                            reload()
                        } label: {
                            Label("启用全部（\(rules.count)）", systemImage: "checkmark.circle")
                        }
                        Button {
                            try? container.sourceRepo.setReplaceRulesEnabled(ids: rules.map(\.id), enabled: false)
                            reload()
                        } label: {
                            Label("禁用全部（\(rules.count)）", systemImage: "xmark.circle")
                        }
                        Button(role: .destructive) {
                            showDeleteAllConfirm = true
                        } label: {
                            Label("清空全部规则", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }

                Button {
                    showCreateSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .confirmationDialog("确认清空全部 \(rules.count) 条净化替换规则？", isPresented: $showDeleteAllConfirm, titleVisibility: .visible) {
            Button("清空全部", role: .destructive) {
                try? container.sourceRepo.deleteReplaceRules(ids: rules.map(\.id))
                reload()
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $editingRule) { rule in
            ReplaceRuleEditorSheet(existing: rule, nextOrderIndex: rules.count) {
                reload()
            }
        }
        .sheet(isPresented: $showCreateSheet) {
            ReplaceRuleEditorSheet(existing: nil, nextOrderIndex: rules.count) {
                reload()
            }
        }
        .sheet(isPresented: $showImportSheet) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 12) {
                    Text("粘贴 Legado 替换规则 JSON（对象或数组）或订阅链接：")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $importInput)
                        .font(.system(.caption, design: .monospaced))
                        .padding(8)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.3))
                        )
                    if isImporting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在导入替换规则…").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let importMessage {
                        Text(importMessage)
                            .font(.footnote)
                            .foregroundStyle(importMessage.hasPrefix("成功") ? .green : .red)
                    }
                }
                .padding()
                .navigationTitle("导入替换规则")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消") { showImportSheet = false }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("导入") {
                            Task { await runRuleImport() }
                        }
                        .fontWeight(.semibold)
                        .disabled(isImporting || importInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .onAppear { reload() }
    }

    private func runRuleImport() async {
        isImporting = true
        importMessage = nil
        defer { isImporting = false }

        let trimmed = importInput.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let data: Data
            if (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) && !trimmed.contains("\n"),
               let url = URL(string: trimmed) {
                var req = URLRequest(url: url, timeoutInterval: 20)
                req.setValue(HTTPExecutor.defaultMobileUA, forHTTPHeaderField: "User-Agent")
                let (downloaded, _) = try await URLSession.shared.data(for: req)
                data = downloaded
            } else {
                guard let utf8 = trimmed.data(using: .utf8) else {
                    importMessage = "导入失败：无效的文本编码"
                    return
                }
                data = utf8
            }

            let count = try container.sourceRepo.importLegadoReplaceRulesData(data)
            importMessage = "成功导入 \(count) 条替换规则"
            reload()
            try? await Task.sleep(for: .milliseconds(650))
            showImportSheet = false
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func exportAllRulesToClipboard() {
        let payload: [[String: Any]] = rules.map { r in
            [
                "name": r.name,
                "pattern": r.pattern,
                "replacement": r.replacement,
                "isRegex": r.isRegex,
                "scope": r.scope ?? "",
                "isEnabled": r.enabled
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            UIPasteboard.general.string = str
            toastMessage = "已复制 \(rules.count) 条规则 JSON 到剪贴板"
            Task {
                try? await Task.sleep(for: .seconds(2))
                await MainActor.run { toastMessage = nil }
            }
        }
    }

    private func reload() {
        rules = (try? container.sourceRepo.fetchReplaceRules(enabledOnly: false)) ?? []
    }
}

private struct ReplaceRuleEditorSheet: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.dismiss) private var dismiss

    let existing: ReplaceRuleRecord?
    let nextOrderIndex: Int
    let onSaved: () -> Void

    @State private var name = ""
    @State private var pattern = ""
    @State private var replacement = ""
    @State private var isRegex = true
    @State private var scope = ""
    @State private var enabled = true
    @State private var sampleText = ""
    @State private var showDeleteConfirm = false

    private var regexValidationError: String? {
        guard isRegex, !pattern.isEmpty else { return nil }
        do {
            _ = try NSRegularExpression(pattern: pattern, options: [])
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var previewResult: (text: String, matchCount: Int)? {
        guard !sampleText.isEmpty, !pattern.isEmpty, regexValidationError == nil else { return nil }
        if isRegex {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            let fullRange = NSRange(location: 0, length: (sampleText as NSString).length)
            let count = regex.numberOfMatches(in: sampleText, options: [], range: fullRange)
            let out = regex.stringByReplacingMatches(in: sampleText, options: [], range: fullRange, withTemplate: replacement)
            return (out, count)
        } else {
            let parts = sampleText.components(separatedBy: pattern)
            let count = max(0, parts.count - 1)
            let out = sampleText.replacingOccurrences(of: pattern, with: replacement)
            return (out, count)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("规则内容") {
                    TextField("规则名称（例如：去网站水印）", text: $name)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("匹配内容 / 正则表达式")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("例如：(?i)(记住本站|最新章节).*", text: $pattern, axis: .vertical)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2...5)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if let regexValidationError {
                            Text("正则语法错误：\(regexValidationError)")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("替换为（留空表示删除）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("留空删除，正则可用 $1 等分组", text: $replacement, axis: .vertical)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1...4)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Toggle("使用正则表达式", isOn: $isRegex)
                    Toggle("启用此规则", isOn: $enabled)
                }

                Section {
                    TextField("留空全局生效；逗号分隔书名或域名，如 example.com,凡人", text: $scope)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("作用范围（可选）")
                } footer: {
                    Text("填写书名关键词或书源域名时，仅对匹配的书籍/书源生效。")
                }

                Section("实时测试预览") {
                    TextField("粘贴一段含广告的正文测试效果…", text: $sampleText, axis: .vertical)
                        .font(.caption)
                        .lineLimit(2...6)

                    if let previewResult {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(previewResult.matchCount > 0 ? "✓ 命中 \(previewResult.matchCount) 处" : "未命中任何内容")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(previewResult.matchCount > 0 ? .green : .secondary)
                            Text(previewResult.text)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }

                if let existing {
                    Section {
                        Button("删除此规则", role: .destructive) {
                            showDeleteConfirm = true
                        }
                    }
                    .confirmationDialog("确认删除规则「\(existing.name)」？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                        Button("确认删除", role: .destructive) {
                            try? container.sourceRepo.deleteReplaceRule(id: existing.id)
                            onSaved()
                            dismiss()
                        }
                        Button("取消", role: .cancel) {}
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增净化规则" : "编辑净化规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        let trimmedScope = scope.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let record = ReplaceRuleRecord(
                            id: existing?.id ?? UUID().uuidString,
                            name: trimmedName.isEmpty ? "自定义规则" : trimmedName,
                            pattern: pattern,
                            replacement: replacement,
                            isRegex: isRegex,
                            scope: trimmedScope.isEmpty ? nil : trimmedScope,
                            enabled: enabled,
                            orderIndex: existing?.orderIndex ?? nextOrderIndex
                        )
                        try? container.sourceRepo.upsertReplaceRule(record)
                        onSaved()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(pattern.isEmpty || regexValidationError != nil)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    pattern = existing.pattern
                    replacement = existing.replacement
                    isRegex = existing.isRegex
                    scope = existing.scope ?? ""
                    enabled = existing.enabled
                }
            }
        }
    }
}
