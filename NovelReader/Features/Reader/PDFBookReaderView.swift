import PDFKit
import SwiftUI
import UIKit

/// Native iOS `PDFKit` reader for imported local PDF books.
/// Supports vector rendering, pinch-to-zoom, horizontal/vertical display modes, night-mode color inversion,
/// PDF outline table of contents, full-text search, reading progress persistence, and an optional text-reflow mode.
struct PDFBookReaderView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.scenePhase) private var scenePhase

    let book: BookRecord

    @AppStorage("novel_reader.pdf_horizontal_paging") private var horizontalPaging = true
    @AppStorage("novel_reader.pdf_night_invert") private var nightInvert = false

    @State private var document: PDFDocument?
    @State private var loadError: String?
    @State private var currentPageIndex = 0
    @State private var totalPages = 0
    @State private var jumpRequest: PDFJumpRequest?

    @State private var showHUD = false
    @State private var showOutlineSheet = false
    @State private var showSearchSheet = false
    @State private var isReflowMode = false
    @State private var keepScreenAwake = TypographyConfig.load().keepScreenAwake
    @State private var config = TypographyConfig.load()

    // Outline items flattened with indentation level
    @State private var outlineItems: [PDFOutlineItem] = []

    // Search state
    @State private var searchQuery = ""
    @State private var searchHits: [PDFSearchHit] = []
    @State private var isSearching = false
    @State private var activeSelection: PDFSelection?

    private var theme: ReaderTheme { config.theme }
    private var shouldInvertColors: Bool { nightInvert || theme.isDark }

    var body: some View {
        ZStack {
            (isReflowMode ? theme.backgroundColor : (shouldInvertColors ? Color.black : Color(.systemGroupedBackground)))
                .ignoresSafeArea()

            if let document {
                if isReflowMode {
                    reflowTextView(document: document)
                } else {
                    PDFKitRepresentable(
                        document: document,
                        horizontalPaging: horizontalPaging,
                        nightInvert: shouldInvertColors,
                        jumpRequest: jumpRequest,
                        highlightedSelection: activeSelection,
                        onPageChanged: { newIndex in
                            guard newIndex != currentPageIndex else { return }
                            currentPageIndex = newIndex
                            persistProgress(pageIndex: newIndex)
                        },
                        onCenterTap: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showHUD.toggle()
                            }
                        }
                    )
                    .modifier(PDFNightInvertModifier(enabled: shouldInvertColors))
                    .ignoresSafeArea(edges: .bottom)
                }

                // Persistent subtle page footer when HUD is hidden
                if !showHUD && totalPages > 0 {
                    VStack {
                        Spacer()
                        HStack {
                            Text(book.title)
                                .lineLimit(1)
                            Spacer()
                            Text("\(currentPageIndex + 1) / \(totalPages)")
                                .monospacedDigit()
                        }
                        .font(.caption2)
                        .foregroundStyle(shouldInvertColors ? Color.white.opacity(0.45) : Color.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                        .allowsHitTesting(false)
                    }
                }

                if showHUD {
                    hudOverlay(document: document)
                        .transition(.opacity)
                }
            } else if let loadError {
                VStack(spacing: 14) {
                    Image(systemName: "doc.richtext")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("返回书架") {
                        container.closeReader()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView("加载 PDF…")
            }
        }
        .statusBarHidden(!showHUD)
        .onAppear {
            loadDocument()
            syncIdleTimer()
        }
        .onChange(of: keepScreenAwake) { _, _ in syncIdleTimer() }
        .onChange(of: scenePhase) { _, _ in syncIdleTimer() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            persistProgress(pageIndex: currentPageIndex)
        }
        .sheet(isPresented: $showOutlineSheet) {
            outlineSheet
        }
        .sheet(isPresented: $showSearchSheet) {
            searchSheet
        }
    }

    // MARK: - HUD Overlay

    private func hudOverlay(document: PDFDocument) -> some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 12) {
                Button {
                    container.closeReader()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 34, height: 34)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(book.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .lineLimit(1)
                    if totalPages > 0 {
                        Text("第 \(currentPageIndex + 1) / \(totalPages) 页")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(theme.hudSecondaryTextColor)
                    }
                }

                Spacer(minLength: 4)

                Button {
                    showSearchSheet = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("搜索全文")

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isReflowMode.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: isReflowMode ? "doc.richtext" : "doc.plaintext")
                            .font(.system(size: 14))
                        Text(isReflowMode ? "原版" : "重排")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(theme.hudPrimaryTextColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(theme.hudPrimaryTextColor.opacity(0.08), in: Capsule())
                }
                .accessibilityLabel(isReflowMode ? "切回原版 PDF" : "切换纯文字重排")

                Menu {
                    Button {
                        horizontalPaging.toggle()
                    } label: {
                        Label(
                            horizontalPaging ? "切换为上下连续滚动" : "切换为左右翻页",
                            systemImage: horizontalPaging ? "arrow.up.and.down" : "arrow.left.and.right"
                        )
                    }

                    Button {
                        nightInvert.toggle()
                    } label: {
                        Label(
                            nightInvert ? "关闭 PDF 夜间反色" : "开启 PDF 夜间反色",
                            systemImage: nightInvert ? "sun.max" : "moon.fill"
                        )
                    }

                    if isReflowMode {
                        Button {
                            config.enableT2S.toggle()
                            config.save()
                        } label: {
                            Label(config.enableT2S ? "切回原文繁体" : "开启繁转简", systemImage: "character.book.closed")
                        }
                    }

                    Button {
                        keepScreenAwake.toggle()
                        config.keepScreenAwake = keepScreenAwake
                        config.save()
                    } label: {
                        Label(
                            keepScreenAwake ? "关闭屏幕常亮" : "保持屏幕常亮",
                            systemImage: keepScreenAwake ? "sun.max.fill" : "sun.max"
                        )
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 32, height: 32)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(theme.hudSurfaceColor.ignoresSafeArea(edges: .top))
            .overlay(alignment: .bottom) { Divider() }

            Spacer()

            // Bottom bar
            VStack(spacing: 12) {
                if totalPages > 1 {
                    HStack(spacing: 12) {
                        Button {
                            jump(to: max(0, currentPageIndex - 1))
                        } label: {
                            Text("上一页")
                                .font(.caption)
                                .foregroundStyle(theme.hudPrimaryTextColor)
                        }
                        .disabled(currentPageIndex <= 0)

                        Slider(
                            value: Binding(
                                get: { Double(currentPageIndex) },
                                set: { newVal in
                                    let idx = max(0, min(totalPages - 1, Int(newVal.rounded())))
                                    jump(to: idx)
                                }
                            ),
                            in: 0...Double(max(1, totalPages - 1)),
                            step: 1
                        )
                        .tint(theme.hudAccentColor)

                        Button {
                            jump(to: min(totalPages - 1, currentPageIndex + 1))
                        } label: {
                            Text("下一页")
                                .font(.caption)
                                .foregroundStyle(theme.hudPrimaryTextColor)
                        }
                        .disabled(currentPageIndex >= totalPages - 1)
                    }
                }

                HStack {
                    Button {
                        showOutlineSheet = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 17))
                            Text(outlineItems.isEmpty ? "跳页" : "目录")
                                .font(.caption2)
                        }
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                    }

                    Button {
                        horizontalPaging.toggle()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: horizontalPaging ? "book.pages" : "scroll")
                                .font(.system(size: 17))
                            Text(horizontalPaging ? "翻页" : "滚动")
                                .font(.caption2)
                        }
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                    }

                    Button {
                        nightInvert.toggle()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: shouldInvertColors ? "moon.fill" : "sun.max")
                                .font(.system(size: 17))
                            Text(shouldInvertColors ? "夜间" : "原色")
                                .font(.caption2)
                        }
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                    }

                    if isReflowMode {
                        Button {
                            config.fontSize = max(13, config.fontSize - 1)
                            config.save()
                        } label: {
                            VStack(spacing: 4) {
                                Text("A-")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("字号")
                                    .font(.caption2)
                            }
                            .foregroundStyle(theme.hudPrimaryTextColor)
                            .frame(maxWidth: .infinity)
                        }

                        Button {
                            config.fontSize = min(30, config.fontSize + 1)
                            config.save()
                        } label: {
                            VStack(spacing: 4) {
                                Text("A+")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("\(Int(config.fontSize))")
                                    .font(.caption2)
                            }
                            .foregroundStyle(theme.hudPrimaryTextColor)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(theme.hudSurfaceColor.ignoresSafeArea(edges: .bottom))
            .overlay(alignment: .top) { Divider() }
        }
    }

    // MARK: - Optional Text Reflow Mode (for text-based PDFs)

    private func reflowTextView(document: PDFDocument) -> some View {
        let rawPageText = document.page(at: currentPageIndex)?.string?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayText = config.enableT2S
            ? TextCleaner.convertTraditionalToSimplified(rawPageText)
            : rawPageText
        let paragraphs = displayText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        return GeometryReader { outer in
            ScrollView {
                VStack(alignment: .leading, spacing: config.paragraphSpacing) {
                    Text("第 \(currentPageIndex + 1) / \(totalPages) 页")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.textColor.opacity(0.55))

                    if paragraphs.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "photo.on.rectangle")
                                .font(.title2)
                                .foregroundStyle(theme.textColor.opacity(0.5))
                            Text("本页未检测到可提取文字（可能是扫描图片页），可切回「原版」阅读。")
                                .font(.subheadline)
                                .foregroundStyle(theme.textColor.opacity(0.7))
                                .multilineTextAlignment(.center)
                            Button("切回原版 PDF") {
                                isReflowMode = false
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.hudAccentColor)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                            Text("　　" + para)
                                .font(.system(size: config.fontSize))
                                .lineSpacing(config.lineSpacing)
                                .foregroundStyle(theme.textColor)
                        }
                    }

                    HStack {
                        Button("上一页") {
                            jump(to: max(0, currentPageIndex - 1))
                        }
                        .buttonStyle(.bordered)
                        .disabled(currentPageIndex <= 0)
                        Spacer()
                        Button("下一页") {
                            jump(to: min(totalPages - 1, currentPageIndex + 1))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.hudAccentColor)
                        .disabled(currentPageIndex >= totalPages - 1)
                    }
                    .padding(.top, 20)
                }
                .padding(.horizontal, config.horizontalMargin)
                .padding(.vertical, 36)
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                let ratio = location.x / max(1, outer.size.width)
                if ratio < 0.25 {
                    if currentPageIndex > 0 { jump(to: currentPageIndex - 1) }
                } else if ratio > 0.75 {
                    if currentPageIndex + 1 < totalPages { jump(to: currentPageIndex + 1) }
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showHUD.toggle()
                    }
                }
            }
        }
    }

    // MARK: - Outline / Page Jump Sheet

    private var outlineSheet: some View {
        NavigationStack {
            List {
                if !outlineItems.isEmpty {
                    Section("PDF 目录大纲") {
                        ForEach(outlineItems) { item in
                            Button {
                                jump(to: item.pageIndex)
                                showOutlineSheet = false
                                showHUD = false
                            } label: {
                                HStack {
                                    Text(item.title)
                                        .font(item.depth == 0 ? .subheadline.weight(.medium) : .subheadline)
                                        .foregroundStyle(item.pageIndex == currentPageIndex ? Color.accentColor : Color.primary)
                                        .padding(.leading, CGFloat(min(item.depth, 4)) * 14)
                                    Spacer()
                                    Text("P.\(item.pageIndex + 1)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("全部页面（共 \(totalPages) 页）") {
                    ForEach(0..<totalPages, id: \.self) { idx in
                        Button {
                            jump(to: idx)
                            showOutlineSheet = false
                            showHUD = false
                        } label: {
                            HStack {
                                Text("第 \(idx + 1) 页")
                                    .foregroundStyle(idx == currentPageIndex ? Color.accentColor : Color.primary)
                                Spacer()
                                if idx == currentPageIndex {
                                    Image(systemName: "checkmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("目录与跳页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showOutlineSheet = false }
                }
            }
        }
    }

    // MARK: - Full-Text Search Sheet

    private var searchSheet: some View {
        NavigationStack {
            List {
                if isSearching {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在搜索全文…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView(
                        "搜索 PDF 全文",
                        systemImage: "magnifyingglass",
                        description: Text("输入关键词快速定位所在页码（仅适用于含文字层的 PDF）。")
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else if searchHits.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    Section("找到 \(searchHits.count) 处匹配") {
                        ForEach(searchHits) { hit in
                            Button {
                                activeSelection = hit.selection
                                jump(to: hit.pageIndex)
                                showSearchSheet = false
                                showHUD = false
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("第 \(hit.pageIndex + 1) 页")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                    Text(hit.excerpt)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "输入搜索词")
            .onSubmit(of: .search) {
                runPDFSearch()
            }
            .navigationTitle("全文搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showSearchSheet = false }
                }
            }
        }
    }

    // MARK: - Helpers

    private func loadDocument() {
        guard let fileURL = book.localPDFFileURL,
              FileManager.default.fileExists(atPath: fileURL.path),
              let doc = PDFDocument(url: fileURL) else {
            loadError = "未找到本地 PDF 文件，可能已被移除，请重新导入。"
            return
        }
        document = doc
        totalPages = doc.pageCount
        outlineItems = extractOutlines(from: doc)

        let saved = try? container.bookRepo.fetchProgress(bookId: book.id)
        let restoredPage = max(0, min(max(0, doc.pageCount - 1), saved?.charOffset ?? 0))
        currentPageIndex = restoredPage
        jumpRequest = PDFJumpRequest(pageIndex: restoredPage)
    }

    private func jump(to index: Int) {
        guard totalPages > 0 else { return }
        let clamped = max(0, min(totalPages - 1, index))
        currentPageIndex = clamped
        jumpRequest = PDFJumpRequest(pageIndex: clamped)
        persistProgress(pageIndex: clamped)
    }

    private func persistProgress(pageIndex: Int) {
        guard totalPages > 0 else { return }
        let progress = ReadingProgressRecord(
            bookId: book.id,
            chapterId: "pdf-page-\(pageIndex)",
            chapterUrl: book.bookUrl,
            chapterTitle: "第 \(pageIndex + 1) 页",
            charOffset: pageIndex,
            chapterPercent: Double(pageIndex + 1) / Double(totalPages),
            updatedAt: Date().timeIntervalSince1970
        )
        try? container.bookRepo.saveProgress(progress)
    }

    private func extractOutlines(from doc: PDFDocument) -> [PDFOutlineItem] {
        guard let root = doc.outlineRoot else { return [] }
        var items: [PDFOutlineItem] = []

        func walk(_ node: PDFOutline, depth: Int) {
            for i in 0..<node.numberOfChildren {
                guard let child = node.child(at: i) else { continue }
                if let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !label.isEmpty,
                   let page = child.destination?.page {
                    let idx = doc.index(for: page)
                    if idx != NSNotFound {
                        items.append(PDFOutlineItem(title: label, pageIndex: idx, depth: depth))
                    }
                }
                walk(child, depth: depth + 1)
            }
        }

        walk(root, depth: 0)
        return items
    }

    private func runPDFSearch() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, let doc = document else {
            searchHits = []
            return
        }
        isSearching = true
        let matches = doc.findString(q, withOptions: .caseInsensitive)
        var hits: [PDFSearchHit] = []
        hits.reserveCapacity(min(matches.count, 200))

        for sel in matches.prefix(200) {
            guard let page = sel.pages.first else { continue }
            let idx = doc.index(for: page)
            guard idx != NSNotFound else { continue }

            let extended = (sel.copy() as? PDFSelection) ?? sel
            extended.extendForLineBoundaries()
            let excerpt = (extended.string ?? sel.string ?? q)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            hits.append(PDFSearchHit(pageIndex: idx, excerpt: excerpt, selection: sel))
        }
        searchHits = hits
        isSearching = false
    }

    private func syncIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = (scenePhase == .active && keepScreenAwake)
    }
}

// MARK: - Supporting Models & PDFView Bridge

private struct PDFNightInvertModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .colorInvert()
                .contrast(0.88)
        } else {
            content
        }
    }
}

private struct PDFJumpRequest: Equatable {
    let token = UUID()
    let pageIndex: Int
}

private struct PDFOutlineItem: Identifiable {
    let id = UUID()
    let title: String
    let pageIndex: Int
    let depth: Int
}

private struct PDFSearchHit: Identifiable {
    let id = UUID()
    let pageIndex: Int
    let excerpt: String
    let selection: PDFSelection
}

private struct PDFKitRepresentable: UIViewRepresentable {
    let document: PDFDocument
    let horizontalPaging: Bool
    let nightInvert: Bool
    let jumpRequest: PDFJumpRequest?
    let highlightedSelection: PDFSelection?
    let onPageChanged: (Int) -> Void
    let onCenterTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.document = document
        pdfView.autoScales = true
        pdfView.displayBox = .cropBox
        pdfView.displaysPageBreaks = true
        pdfView.pageShadowsEnabled = false
        applyDisplayMode(to: pdfView)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        pdfView.addGestureRecognizer(tap)

        context.coordinator.observe(pdfView: pdfView)
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.parent = self
        applyDisplayMode(to: pdfView)

        if let req = jumpRequest, context.coordinator.lastJumpToken != req.token {
            context.coordinator.lastJumpToken = req.token
            if let page = document.page(at: req.pageIndex) {
                pdfView.go(to: page)
            }
        }

        if let sel = highlightedSelection {
            pdfView.highlightedSelections = [sel]
            pdfView.go(to: sel)
        }
    }

    private func applyDisplayMode(to pdfView: PDFView) {
        let desiredMode: PDFDisplayMode = horizontalPaging ? .singlePage : .singlePageContinuous
        let desiredDirection: PDFDisplayDirection = horizontalPaging ? .horizontal : .vertical

        if pdfView.displayMode != desiredMode || pdfView.displayDirection != desiredDirection {
            let currentPage = pdfView.currentPage
            pdfView.displayMode = desiredMode
            pdfView.displayDirection = desiredDirection
            pdfView.usePageViewController(horizontalPaging, withViewOptions: nil)
            pdfView.autoScales = true
            if let currentPage {
                pdfView.go(to: currentPage)
            }
        }

        // Keep PDFView on a white canvas when inverting so `.colorInvert()` maps paper → deep black cleanly.
        pdfView.backgroundColor = nightInvert ? .white : .systemGroupedBackground
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: PDFKitRepresentable
        var lastJumpToken: UUID?
        private var observer: NSObjectProtocol?
        private weak var observedView: PDFView?

        init(_ parent: PDFKitRepresentable) {
            self.parent = parent
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func observe(pdfView: PDFView) {
            self.observedView = pdfView
            observer = NotificationCenter.default.addObserver(
                forName: .PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self] _ in
                guard let self,
                      let pdfView = self.observedView,
                      let doc = pdfView.document,
                      let page = pdfView.currentPage else { return }
                let idx = doc.index(for: page)
                if idx != NSNotFound {
                    self.parent.onPageChanged(idx)
                }
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let loc = gesture.location(in: view)
            let ratio = loc.x / max(1, view.bounds.width)
            if ratio >= 0.25 && ratio <= 0.75 {
                parent.onCenterTap()
            } else if parent.horizontalPaging, let pdfView = observedView {
                if ratio < 0.25, pdfView.canGoToPreviousPage {
                    pdfView.goToPreviousPage(nil)
                } else if ratio > 0.75, pdfView.canGoToNextPage {
                    pdfView.goToNextPage(nil)
                }
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}
