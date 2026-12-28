import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum SourceFilterTab: String, CaseIterable, Identifiable {
    case all = "全部"
    case enabled = "已启用"
    case disabled = "已禁用"
    case failed = "失效"

    var id: String { rawValue }
}

/// Network channel filter, kept out of the chip row (it is a secondary axis).
private enum SourceChannelFilter: String, CaseIterable, Identifiable {
    case all = "全部通道"
    case webView = "WebView"
    case http = "HTTP"

    var id: String { rawValue }
}

private enum SourceSortMode: String, CaseIterable, Identifiable {
    case defaultOrder = "默认顺序"
    case testedFastest = "可用与最快优先"
    case weightDesc = "权重从高到低"
    case nameAsc = "名称 A-Z"

    var id: String { rawValue }
}

private enum SourceTestResult: Equatable {
    case testing
    case ok(hits: Int, chapters: Int?, ms: Int)
    case challenge(URL)
    case failed(String)

    var isPassed: Bool {
        if case .ok = self { return true }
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
}

struct SourcesView: View {
    @Environment(AppContainer.self) private var container
    @State private var sources: [BookSourceRecord] = []
    @State private var searchText = ""
    @State private var selectedFilter: SourceFilterTab = .all
    @State private var channelFilter: SourceChannelFilter = .all
    @State private var showFileImporter = false
    @State private var selectedGroup: String? = nil
    @State private var sortMode: SourceSortMode = .defaultOrder

    // Multi-select & batch deletion state
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var confirmDeleteTitle = ""
    @State private var confirmDeleteIds: [String] = []
    @State private var showDeleteConfirm = false

    // Single & batch testing state
    @State private var testKeyword = "凡人"
    @State private var testResults: [String: SourceTestResult] = [:]
    @State private var isBatchTesting = false
    @State private var batchCompleted = 0
    @State private var batchTotal = 0
    @State private var batchTestTask: Task<Void, Never>?
    @State private var activeChallenge: PendingSourceChallenge?
    @State private var showTestKeywordAlert = false

    // Import & editor sheet state
    @State private var showImportSheet = false
    @State private var importURLText = ""
    @State private var importJSONText = ""
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var editingSource: BookSourceRecord?
    @State private var showCreateSourceSheet = false

    private var availableGroups: [String] {
        var set = Set<String>()
        for src in sources {
            if let raw = src.groupName {
                for g in raw.components(separatedBy: CharacterSet(charactersIn: ",，;；")) {
                    let trimmed = g.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { set.insert(trimmed) }
                }
            }
        }
        return Array(set).sorted()
    }

    private var filteredSources: [BookSourceRecord] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = sources.filter { src in
            // 1. Tab filter
            switch selectedFilter {
            case .all: break
            case .enabled: guard src.enabled else { return false }
            case .disabled: guard !src.enabled else { return false }
            case .failed: guard testResults[src.id]?.isFailed == true else { return false }
            }

            // 1b. Channel filter
            switch channelFilter {
            case .all: break
            case .webView: guard src.preferWebView else { return false }
            case .http: guard !src.preferWebView else { return false }
            }

            // 2. Group filter
            if let group = selectedGroup {
                guard let raw = src.groupName, raw.localizedCaseInsensitiveContains(group) else {
                    return false
                }
            }

            // 3. Search keyword
            if !kw.isEmpty {
                let hit = src.name.localizedCaseInsensitiveContains(kw)
                    || src.sourceUrl.localizedCaseInsensitiveContains(kw)
                    || (src.groupName ?? "").localizedCaseInsensitiveContains(kw)
                guard hit else { return false }
            }
            return true
        }

        switch sortMode {
        case .defaultOrder:
            return matched
        case .testedFastest:
            return matched.sorted { lhs, rhs in
                let lr = testResults[lhs.id]
                let rr = testResults[rhs.id]
                let lRank = sortRank(for: lr)
                let rRank = sortRank(for: rr)
                if lRank != rRank { return lRank < rRank }
                if let lms = lr?.latencyMs, let rms = rr?.latencyMs, lms != rms {
                    return lms < rms
                }
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.name < rhs.name
            }
        case .weightDesc:
            return matched.sorted { lhs, rhs in
                if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
                return lhs.name < rhs.name
            }
        case .nameAsc:
            return matched.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        }
    }

    private func sortRank(for result: SourceTestResult?) -> Int {
        switch result {
        case .ok: return 0
        case .challenge: return 1
        case .testing: return 2
        case .none: return 3
        case .failed: return 4
        }
    }

    private var passedCount: Int {
        testResults.values.filter(\.isPassed).count
    }

    private var failedIds: [String] {
        sources.map(\.id).filter { testResults[$0]?.isFailed == true }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Compact quick-entry pills (replaces tall 2-row list section)
                if !isSelecting && searchText.isEmpty {
                    HStack(spacing: 10) {
                        NavigationLink {
                            SearchBooksView()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                Text("跨书源搜书")
                                    .font(.footnote.weight(.medium))
                            }
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }

                        NavigationLink {
                            ReplaceRulesView()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "wand.and.stars")
                                    .font(.caption.weight(.semibold))
                                Text("净化替换规则")
                                    .font(.footnote.weight(.medium))
                            }
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 6)
                    .background(Color(.systemGroupedBackground))
                }

                // Top filter & sort chips bar
                filterBar

                // Batch testing live progress banner
                if isBatchTesting {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("测试中（\(batchCompleted)/\(batchTotal)）· 可用 \(passedCount) · 失效 \(failedIds.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Spacer()
                            Button("停止") {
                                stopBatchTest()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        ProgressView(value: Double(batchCompleted), total: Double(max(1, batchTotal)))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground))
                }

                List {
                    Section {
                        if filteredSources.isEmpty {
                            ContentUnavailableView(
                                sources.isEmpty ? "还没有导入书源" : "没有匹配的书源",
                                systemImage: sources.isEmpty ? "square.stack.3d.up" : "line.3.horizontal.decrease.circle",
                                description: Text(sources.isEmpty ? "点右上角 + 导入 Legado 书源链接或 JSON，或新建空白书源。" : "可以切换上方筛选条件或清空搜索关键词。")
                            )
                        } else {
                            ForEach(filteredSources) { src in
                                sourceRow(src)
                            }
                        }
                    } header: {
                        HStack {
                            Text("书源（\(filteredSources.count) / \(sources.count)）")
                            Spacer()
                            if !failedIds.isEmpty && !isBatchTesting {
                                Button("删失效(\(failedIds.count))") {
                                    confirmDeleteTitle = "删除全部 \(failedIds.count) 个测试失效书源？"
                                    confirmDeleteIds = failedIds
                                    showDeleteConfirm = true
                                }
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.red)
                                .textCase(nil)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)

                // Multi-select bottom action bar
                if isSelecting {
                    multiSelectBottomBar
                }
            }
            .searchable(text: $searchText, prompt: "搜索书源名、分组或网址")
            .navigationTitle("书源")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(isSelecting ? "完成" : "多选") {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            isSelecting.toggle()
                            if !isSelecting { selectedIds.removeAll() }
                        }
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    // 高频操作外露：批量测试一键直达，测试中变停止
                    Button {
                        if isBatchTesting {
                            stopBatchTest()
                        } else {
                            startBatchTest(on: filteredSources)
                        }
                    } label: {
                        Image(systemName: isBatchTesting ? "stop.circle" : "play.circle")
                    }
                    .disabled(!isBatchTesting && filteredSources.isEmpty)

                    Menu {
                        Button {
                            showTestKeywordAlert = true
                        } label: {
                            Label("修改测试词（当前：\(testKeyword)）", systemImage: "text.magnifyingglass")
                        }

                        if !failedIds.isEmpty {
                            Divider()
                            Button {
                                try? container.sourceRepo.setEnabled(ids: failedIds, enabled: false)
                                reload()
                            } label: {
                                Label("禁用全部失效源（\(failedIds.count)）", systemImage: "pause.circle")
                            }
                            Button(role: .destructive) {
                                confirmDeleteTitle = "删除全部 \(failedIds.count) 个测试失效书源？"
                                confirmDeleteIds = failedIds
                                showDeleteConfirm = true
                            } label: {
                                Label("删除全部失效源（\(failedIds.count)）", systemImage: "trash")
                            }
                        }

                        if !filteredSources.isEmpty {
                            Divider()
                            Button {
                                try? container.sourceRepo.setEnabled(ids: filteredSources.map(\.id), enabled: true)
                                reload()
                            } label: {
                                Label("启用当前筛选（\(filteredSources.count)）", systemImage: "checkmark.circle")
                            }
                            Button {
                                try? container.sourceRepo.setEnabled(ids: filteredSources.map(\.id), enabled: false)
                                reload()
                            } label: {
                                Label("禁用当前筛选（\(filteredSources.count)）", systemImage: "xmark.circle")
                            }
                            Button(role: .destructive) {
                                confirmDeleteTitle = "删除当前筛选出的 \(filteredSources.count) 个书源？"
                                confirmDeleteIds = filteredSources.map(\.id)
                                showDeleteConfirm = true
                            } label: {
                                Label("删除当前筛选（\(filteredSources.count)）", systemImage: "trash.fill")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }

                    Menu {
                        Button {
                            importURLText = ""
                            importJSONText = ""
                            importMessage = nil
                            showImportSheet = true
                        } label: {
                            Label("导入 Legado 书源（链接 / JSON）", systemImage: "square.and.arrow.down")
                        }

                        Button {
                            showCreateSourceSheet = true
                        } label: {
                            Label("新建空白书源", systemImage: "doc.badge.plus")
                        }
                    } label: {
                        Label("添加书源", systemImage: "plus")
                    }
                }
            }
            .alert("设置测试关键词", isPresented: $showTestKeywordAlert) {
                TextField("例如：凡人 / 斗破 / 诡秘", text: $testKeyword)
                Button("确定") {}
            } message: {
                Text("单源或批量测试书源时将使用该书名进行搜索校验。")
            }
            .confirmationDialog(confirmDeleteTitle, isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("确认删除（\(confirmDeleteIds.count) 个）", role: .destructive) {
                    try? container.sourceRepo.deleteSources(ids: confirmDeleteIds)
                    for id in confirmDeleteIds {
                        testResults.removeValue(forKey: id)
                        selectedIds.remove(id)
                    }
                    confirmDeleteIds = []
                    reload()
                }
                Button("取消", role: .cancel) {
                    confirmDeleteIds = []
                }
            }
            .sheet(isPresented: $showImportSheet) {
                importSheet
            }
            .sheet(item: $editingSource) { src in
                SourceEditorSheet(source: src, defaultTestKeyword: testKeyword) {
                    testResults.removeValue(forKey: src.id)
                    reload()
                }
            }
            .sheet(isPresented: $showCreateSourceSheet) {
                SourceEditorSheet(source: nil, defaultTestKeyword: testKeyword) {
                    reload()
                }
            }
            .sheet(item: $activeChallenge) { item in
                ChallengeVerificationSheet(url: item.challengeURL) {
                    Task { await testSingleSource(item.source, forceWebView: true) }
                }
            }
            .onAppear { reload() }
            .onDisappear { stopBatchTest() }
        }
    }

    // MARK: - Subviews

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SourceFilterTab.allCases) { tab in
                    let isSelected = selectedFilter == tab
                    let count = badgeCount(for: tab)
                    Button {
                        selectedFilter = tab
                    } label: {
                        HStack(spacing: 4) {
                            Text(tab.rawValue)
                            if let count {
                                Text("\(count)")
                                    .monospacedDigit()
                                    .opacity(0.8)
                            }
                        }
                        .font(.caption.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? .white : .primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            isSelected ? Color.accentColor : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }

                // Channel chip (WebView / HTTP)
                Menu {
                    ForEach(SourceChannelFilter.allCases) { c in
                        Button {
                            channelFilter = c
                        } label: {
                            if channelFilter == c {
                                Label(c.rawValue, systemImage: "checkmark")
                            } else {
                                Text(c.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "network")
                        Text(channelFilter == .all ? "通道" : channelFilter.rawValue)
                            .lineLimit(1)
                    }
                    .font(.caption.weight(channelFilter != .all ? .semibold : .regular))
                    .foregroundStyle(channelFilter != .all ? .white : .primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        channelFilter != .all ? Color.accentColor : Color(.secondarySystemBackground),
                        in: Capsule()
                    )
                }

                // Sort menu chip
                Menu {
                    ForEach(SourceSortMode.allCases) { m in
                        Button {
                            sortMode = m
                        } label: {
                            if sortMode == m {
                                Label(m.rawValue, systemImage: "checkmark")
                            } else {
                                Text(m.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text(sortMode == .defaultOrder ? "排序" : sortMode.rawValue)
                            .lineLimit(1)
                    }
                    .font(.caption.weight(sortMode != .defaultOrder ? .semibold : .regular))
                    .foregroundStyle(sortMode != .defaultOrder ? .white : .primary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        sortMode != .defaultOrder ? Color.accentColor : Color(.secondarySystemBackground),
                        in: Capsule()
                    )
                }

                if !availableGroups.isEmpty {
                    Menu {
                        Button("全部分组") { selectedGroup = nil }
                        Divider()
                        ForEach(availableGroups, id: \.self) { g in
                            Button {
                                selectedGroup = g
                            } label: {
                                if selectedGroup == g {
                                    Label(g, systemImage: "checkmark")
                                } else {
                                    Text(g)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                            Text(selectedGroup ?? "分组")
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                        }
                        .font(.caption.weight(selectedGroup != nil ? .semibold : .regular))
                        .foregroundStyle(selectedGroup != nil ? .white : .primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            selectedGroup != nil ? Color.accentColor : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func badgeCount(for tab: SourceFilterTab) -> Int? {
        switch tab {
        case .all: return sources.count
        case .enabled: return sources.filter(\.enabled).count
        case .disabled: return sources.filter { !$0.enabled }.count
        case .failed: return failedIds.isEmpty ? nil : failedIds.count
        }
    }

    @ViewBuilder
    private func sourceRow(_ src: BookSourceRecord) -> some View {
        let isPicked = selectedIds.contains(src.id)
        let result = testResults[src.id]
        let hostText = URL(string: src.sourceUrl)?.host ?? src.sourceUrl

        HStack(spacing: 10) {
            if isSelecting {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isPicked ? Color.accentColor : .secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if testResults[src.id]?.isFailed == true {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                    }
                    Text(src.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(src.enabled ? .primary : .secondary)
                        .lineLimit(1)

                    Text(src.preferWebView ? "WebView" : "HTTP")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(src.preferWebView ? .orange : .blue)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background((src.preferWebView ? Color.orange : Color.blue).opacity(0.12), in: Capsule())

                    if let group = src.groupName, !group.isEmpty {
                        Text(group)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 6) {
                    Text(hostText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let result {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.quaternary)
                        testResultBadge(for: src, result: result)
                    } else {
                        Text("· 未测试")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 6)

            if !isSelecting {
                Button {
                    Task { await testSingleSource(src, forceWebView: false) }
                } label: {
                    if case .testing = result {
                        ProgressView().controlSize(.small)
                            .frame(width: 28, height: 28)
                    } else {
                        Image(systemName: "play.circle")
                            .font(.system(size: 20))
                            .foregroundStyle(.green)
                            .frame(width: 28, height: 28)
                    }
                }
                .buttonStyle(.plain)

                Toggle("", isOn: Binding(
                    get: { src.enabled },
                    set: { val in
                        try? container.sourceRepo.setEnabled(id: src.id, enabled: val)
                        reload()
                    }
                ))
                .labelsHidden()
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelecting {
                if isPicked {
                    selectedIds.remove(src.id)
                } else {
                    selectedIds.insert(src.id)
                }
            } else {
                editingSource = src
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                try? container.sourceRepo.deleteSource(id: src.id)
                testResults.removeValue(forKey: src.id)
                reload()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                Task { await testSingleSource(src, forceWebView: false) }
            } label: {
                Label("测试", systemImage: "checkmark.seal")
            }
            .tint(.green)

            Button {
                try? container.sourceRepo.setPreferWebView(id: src.id, prefer: !src.preferWebView)
                reload()
            } label: {
                Label(src.preferWebView ? "切HTTP" : "切WV", systemImage: "network")
            }
            .tint(src.preferWebView ? .blue : .orange)
        }
        .contextMenu {
            Button {
                editingSource = src
            } label: {
                Label("编辑书源", systemImage: "pencil")
            }
            Button {
                Task { await testSingleSource(src, forceWebView: false) }
            } label: {
                Label("测试此书源", systemImage: "play.circle")
            }
            Button {
                UIPasteboard.general.string = src.rawJson
            } label: {
                Label("复制书源 JSON", systemImage: "doc.on.doc")
            }
            Button {
                try? container.sourceRepo.setPreferWebView(id: src.id, prefer: !src.preferWebView)
                reload()
            } label: {
                Label(src.preferWebView ? "切换为 HTTP 模式" : "切换为 WebView 模式", systemImage: "network")
            }
            Button(role: .destructive) {
                try? container.sourceRepo.deleteSource(id: src.id)
                testResults.removeValue(forKey: src.id)
                reload()
            } label: {
                Label("删除书源", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func testResultBadge(for src: BookSourceRecord, result: SourceTestResult) -> some View {
        switch result {
        case .testing:
            Text("正在测试搜书与目录…")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .ok(let hits, let chapters, let ms):
            let chapText = chapters.map { " · 目录 \($0) 章" } ?? ""
            HStack(spacing: 4) {
                Text("✓ 可用")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                Text("\(ms)ms · 搜到 \(hits) 本\(chapText)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .challenge(let url):
            HStack(spacing: 8) {
                Text("🛡️ 触发人机验证")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                Button("去验证") {
                    activeChallenge = PendingSourceChallenge(source: src, challengeURL: url)
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
            }
        case .failed(let reason):
            Text("× \(reason)")
                .font(.caption2)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }

    private var multiSelectBottomBar: some View {
        let visibleIds = filteredSources.map(\.id)
        let allVisibleSelected = !visibleIds.isEmpty && visibleIds.allSatisfy { selectedIds.contains($0) }

        return HStack(spacing: 12) {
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
                try? container.sourceRepo.setEnabled(ids: Array(selectedIds), enabled: true)
                reload()
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty)

            Button("禁用") {
                try? container.sourceRepo.setEnabled(ids: Array(selectedIds), enabled: false)
                reload()
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty)

            Button("测试") {
                let picked = sources.filter { selectedIds.contains($0.id) }
                isSelecting = false
                selectedIds.removeAll()
                startBatchTest(on: picked)
            }
            .font(.footnote)
            .disabled(selectedIds.isEmpty || isBatchTesting)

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

    // MARK: - Testing Logic

    private func stopBatchTest() {
        batchTestTask?.cancel()
        batchTestTask = nil
        isBatchTesting = false
    }

    private func testSingleSource(_ src: BookSourceRecord, forceWebView: Bool) async {
        testResults[src.id] = .testing
        let outcome = await Self.probeSource(
            src,
            keyword: testKeyword,
            verifyToc: true,
            forceWebView: forceWebView,
            contentService: container.contentService
        )
        testResults[src.id] = outcome
    }

    private func startBatchTest(on targets: [BookSourceRecord]) {
        stopBatchTest()
        guard !targets.isEmpty else { return }

        let kw = testKeyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "凡人" : testKeyword
        let contentService = container.contentService

        batchTotal = targets.count
        batchCompleted = 0
        isBatchTesting = true

        let httpTargets = targets.filter { !$0.preferWebView }
        let webTargets = targets.filter { $0.preferWebView }

        batchTestTask = Task.detached(priority: .userInitiated) {
            // 1. High-concurrency HTTP batch check (16 lanes, search-level fast validation)
            if !httpTargets.isEmpty {
                let maxConcurrency = 16
                var nextIdx = 0

                await withTaskGroup(of: (String, SourceTestResult).self) { group in
                    let initial = min(maxConcurrency, httpTargets.count)
                    while nextIdx < initial {
                        let src = httpTargets[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            let res = await Self.probeSource(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService)
                            return (src.id, res)
                        }
                    }

                    for await (id, res) in group {
                        if Task.isCancelled { break }
                        await MainActor.run {
                            self.testResults[id] = res
                            self.batchCompleted += 1
                        }
                        if nextIdx < httpTargets.count && !Task.isCancelled {
                            let src = httpTargets[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                let res = await Self.probeSource(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService)
                                return (src.id, res)
                            }
                        }
                    }
                }
            }

            // 2. Serial WebView check (avoids tripping site rate limits)
            for src in webTargets {
                if Task.isCancelled { break }
                let res = await Self.probeSource(src, keyword: kw, verifyToc: false, forceWebView: false, contentService: contentService)
                await MainActor.run {
                    self.testResults[src.id] = res
                    self.batchCompleted += 1
                }
            }

            await MainActor.run {
                self.isBatchTesting = false
                if self.passedCount > 0 && self.sortMode == .defaultOrder {
                    self.sortMode = .testedFastest
                }
            }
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
        if searchUrl.hasPrefix("data:") {
            return .failed("暂不支持 data: 协议源")
        }
        if let unsupported = LegadoJSRuntime.detectUnsupportedJavaReflection(in: searchUrl) {
            return .failed("依赖 Android 类（\(unsupported)）")
        }

        let started = Date()
        do {
            let hits = try await contentService.search(keyword: keyword, sourceRecord: src, forceWebView: forceWebView)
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
            return .failed("已被网站封禁 (Blocked)")
        } catch FetchError.cloudflareChallenge(let url) {
            return .challenge(url)
        } catch FetchError.httpStatus(let code) {
            return .failed("HTTP \(code)")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private var importSheet: some View {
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
                // Prefill from clipboard so paste-one-tap imports just work.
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
                    Button("取消") { showImportSheet = false }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("导入") {
                        Task { await runImport() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isImporting || (importURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && importJSONText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
    }

    private func importFromFile(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let repo = container.sourceRepo
        do {
            let data = try Data(contentsOf: url)
            let report = try await Task.detached(priority: .userInitiated) {
                try repo.importLegadoData(data)
            }.value
            importMessage = "成功导入 \(report.imported) 个书源（跳过 \(report.skipped)）"
            reload()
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

        // Allow pasting a URL into either the URL box or the big JSON TextEditor
        let candidateURLString: String?
        if !urlField.isEmpty {
            candidateURLString = urlField
        } else if (jsonField.hasPrefix("http://") || jsonField.hasPrefix("https://")) && !jsonField.contains("\n") {
            candidateURLString = jsonField
        } else {
            candidateURLString = nil
        }

        let repo = container.sourceRepo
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
                    try repo.importLegadoData(data)
                }.value
            } else {
                guard let data = jsonField.data(using: .utf8) else {
                    importMessage = "导入失败：文本编码无效"
                    return
                }
                report = try await Task.detached(priority: .userInitiated) {
                    try repo.importLegadoData(data)
                }.value
            }

            let skipNote = report.skipped > 0 ? "（跳过 \(report.skipped) 条非文字/无效源）" : ""
            importMessage = "成功导入 \(report.imported) 个书源\(skipNote)"
            reload()
            try? await Task.sleep(for: .milliseconds(700))
            showImportSheet = false
        } catch {
            importMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    private func reload() {
        sources = (try? container.sourceRepo.fetchAllSources()) ?? []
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
