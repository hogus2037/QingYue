import BookFormatKit
import SwiftUI
import UIKit

enum CBZReadingMode: String, CaseIterable, Identifiable {
    case pagedLTR = "左开翻页"
    case pagedRTL = "日漫右开"
    case verticalStrip = "条漫竖滑"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .pagedLTR: return "arrow.right.to.line"
        case .pagedRTL: return "arrow.left.to.line"
        case .verticalStrip: return "scroll"
        }
    }
}

/// Native comic reader for imported local CBZ archives backed by `BookFormatKit.CBZArchiveReader`.
/// Lazily decompresses pages on demand with a bounded memory cache and supports LTR, Manga RTL,
/// and continuous vertical webtoon strip reading with pinch-to-zoom.
struct CBZBookReaderView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.scenePhase) private var scenePhase

    let book: BookRecord

    @AppStorage("novel_reader.cbz_default_mode") private var defaultModeRaw: String = CBZReadingMode.pagedLTR.rawValue

    @State private var reader: CBZArchiveReader?
    @State private var imageCache = CBZPageImageCache()
    @State private var loadError: String?
    @State private var currentPageIndex = 0
    @State private var totalPages = 0
    @State private var readingMode: CBZReadingMode = .pagedLTR

    @State private var showHUD = false
    @State private var showPageListSheet = false
    @State private var keepScreenAwake = TypographyConfig.load().keepScreenAwake

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let reader, totalPages > 0 {
                Group {
                    switch readingMode {
                    case .pagedLTR:
                        pagedReader(reader: reader, isRTL: false)
                    case .pagedRTL:
                        pagedReader(reader: reader, isRTL: true)
                    case .verticalStrip:
                        verticalStripReader(reader: reader)
                    }
                }
                .ignoresSafeArea()

                if !showHUD {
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
                        .foregroundStyle(Color.white.opacity(0.55))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                        .allowsHitTesting(false)
                    }
                }

                if showHUD {
                    hudOverlay(reader: reader)
                        .transition(.opacity)
                }
            } else if let loadError {
                VStack(spacing: 14) {
                    Image(systemName: "photo.stack")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("返回书架") {
                        container.closeReader()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView("加载 CBZ…")
                    .tint(.white)
                    .foregroundStyle(.white)
            }
        }
        .statusBarHidden(!showHUD)
        .task {
            await loadArchive()
            syncIdleTimer()
        }
        .onChange(of: currentPageIndex) { _, newIndex in
            persistProgress(pageIndex: newIndex)
            if let reader {
                imageCache.prefetch(around: newIndex, reader: reader)
            }
        }
        .onChange(of: keepScreenAwake) { _, _ in syncIdleTimer() }
        .onChange(of: scenePhase) { _, _ in syncIdleTimer() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            persistProgress(pageIndex: currentPageIndex)
            imageCache.clear()
        }
        .sheet(isPresented: $showPageListSheet) {
            pageListSheet
        }
    }

    // MARK: - Paged Mode (LTR & Manga RTL)

    private func pagedReader(reader: CBZArchiveReader, isRTL: Bool) -> some View {
        TabView(selection: $currentPageIndex) {
            ForEach(0..<totalPages, id: \.self) { index in
                CBZZoomablePageView(
                    index: index,
                    reader: reader,
                    cache: imageCache,
                    onTapZone: { ratio in
                        if ratio < 0.25 {
                            stepPage(delta: isRTL ? 1 : -1)
                        } else if ratio > 0.75 {
                            stepPage(delta: isRTL ? -1 : 1)
                        } else {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showHUD.toggle()
                            }
                        }
                    }
                )
                .tag(index)
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
    }

    // MARK: - Vertical Webtoon Strip Mode

    private func verticalStripReader(reader: CBZArchiveReader) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(0..<totalPages, id: \.self) { index in
                        CBZStripImageRow(index: index, reader: reader, cache: imageCache)
                            .id(index)
                            .onAppear {
                                currentPageIndex = index
                            }
                    }
                }
            }
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showHUD.toggle()
                }
            }
            .onAppear {
                if currentPageIndex > 0 {
                    proxy.scrollTo(currentPageIndex, anchor: .top)
                }
            }
        }
    }

    // MARK: - HUD

    private func hudOverlay(reader: CBZArchiveReader) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    container.closeReader()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(book.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("第 \(currentPageIndex + 1) / \(totalPages) 页 · \(readingMode.rawValue)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                }

                Spacer()

                Menu {
                    Picker("阅读方向", selection: $readingMode) {
                        ForEach(CBZReadingMode.allCases) { mode in
                            Label(mode.rawValue, systemImage: mode.iconName).tag(mode)
                        }
                    }
                    .onChange(of: readingMode) { _, newMode in
                        defaultModeRaw = newMode.rawValue
                    }

                    Divider()

                    Button {
                        keepScreenAwake.toggle()
                    } label: {
                        Label(
                            keepScreenAwake ? "关闭屏幕常亮" : "保持屏幕常亮",
                            systemImage: keepScreenAwake ? "sun.max.fill" : "sun.max"
                        )
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.86).ignoresSafeArea(edges: .top))

            Spacer()

            VStack(spacing: 12) {
                if totalPages > 1 {
                    HStack(spacing: 12) {
                        Button("上一页") {
                            stepPage(delta: -1)
                        }
                        .font(.caption)
                        .foregroundStyle(.white)
                        .disabled(currentPageIndex <= 0)

                        Slider(
                            value: Binding(
                                get: { Double(currentPageIndex) },
                                set: { newVal in
                                    currentPageIndex = max(0, min(totalPages - 1, Int(newVal.rounded())))
                                }
                            ),
                            in: 0...Double(max(1, totalPages - 1)),
                            step: 1
                        )
                        .tint(.orange)

                        Button("下一页") {
                            stepPage(delta: 1)
                        }
                        .font(.caption)
                        .foregroundStyle(.white)
                        .disabled(currentPageIndex >= totalPages - 1)
                    }
                }

                HStack {
                    Button {
                        showPageListSheet = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "square.grid.2x2")
                                .font(.system(size: 17))
                            Text("跳页")
                                .font(.caption2)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                    }

                    ForEach(CBZReadingMode.allCases) { mode in
                        Button {
                            readingMode = mode
                            defaultModeRaw = mode.rawValue
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: mode.iconName)
                                    .font(.system(size: 17))
                                Text(mode.rawValue)
                                    .font(.caption2)
                            }
                            .foregroundStyle(readingMode == mode ? Color.orange : Color.white.opacity(0.85))
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(Color.black.opacity(0.86).ignoresSafeArea(edges: .bottom))
        }
    }

    // MARK: - Page List Sheet

    private var pageListSheet: some View {
        NavigationStack {
            List {
                ForEach(0..<totalPages, id: \.self) { idx in
                    Button {
                        currentPageIndex = idx
                        showPageListSheet = false
                        showHUD = false
                    } label: {
                        HStack {
                            Text("第 \(idx + 1) 页")
                                .font(.subheadline.weight(idx == currentPageIndex ? .semibold : .regular))
                                .foregroundStyle(idx == currentPageIndex ? Color.accentColor : Color.primary)
                            if let reader {
                                Text(reader.pageName(at: idx))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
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
            .navigationTitle("选择页面（共 \(totalPages) 页）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { showPageListSheet = false }
                }
            }
        }
    }

    // MARK: - Lifecycle & Persistence

    private func loadArchive() async {
        guard let fileURL = book.localCBZFileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            loadError = "未找到本地 CBZ 文件，可能已被移除，请重新导入。"
            return
        }

        do {
            let opened = try await Task.detached(priority: .userInitiated) {
                try CBZArchiveReader(fileURL: fileURL)
            }.value
            reader = opened
            totalPages = opened.pageCount

            if opened.comicInfo?.isMangaRightToLeft == true {
                readingMode = .pagedRTL
            } else {
                readingMode = CBZReadingMode(rawValue: defaultModeRaw) ?? .pagedLTR
            }

            let saved = try? container.bookRepo.fetchProgress(bookId: book.id)
            let restored = max(0, min(max(0, opened.pageCount - 1), saved?.charOffset ?? 0))
            currentPageIndex = restored
            imageCache.prefetch(around: restored, reader: opened)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func stepPage(delta: Int) {
        let next = currentPageIndex + delta
        guard next >= 0, next < totalPages else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            currentPageIndex = next
        }
    }

    private func persistProgress(pageIndex: Int) {
        guard totalPages > 0 else { return }
        let progress = ReadingProgressRecord(
            bookId: book.id,
            chapterId: "cbz-page-\(pageIndex)",
            chapterUrl: book.bookUrl,
            chapterTitle: "第 \(pageIndex + 1) 页",
            charOffset: pageIndex,
            chapterPercent: Double(pageIndex + 1) / Double(totalPages),
            updatedAt: Date().timeIntervalSince1970
        )
        try? container.bookRepo.saveProgress(progress)
    }

    private func syncIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = (scenePhase == .active && keepScreenAwake)
    }
}

// MARK: - Bounded Page Image Cache & Zoomable Page Views

private final class CBZPageImageCache: @unchecked Sendable {
    private let cache = NSCache<NSNumber, UIImage>()

    init() {
        cache.countLimit = 12
    }

    func imageSync(at index: Int) -> UIImage? {
        cache.object(forKey: NSNumber(value: index))
    }

    func loadImage(at index: Int, reader: CBZArchiveReader) async -> UIImage? {
        if let hit = imageSync(at: index) { return hit }
        let loaded: UIImage? = await Task.detached(priority: .userInitiated) {
            guard let data = try? reader.imageData(at: index) else { return nil }
            return UIImage(data: data)
        }.value
        if let loaded {
            cache.setObject(loaded, forKey: NSNumber(value: index))
        }
        return loaded
    }

    func prefetch(around index: Int, reader: CBZArchiveReader) {
        let targets = [index - 1, index + 1, index + 2].filter { $0 >= 0 && $0 < reader.pageCount }
        for idx in targets where imageSync(at: idx) == nil {
            Task.detached(priority: .utility) { [weak self] in
                guard let self, let data = try? reader.imageData(at: idx), let img = UIImage(data: data) else { return }
                self.cache.setObject(img, forKey: NSNumber(value: idx))
            }
        }
    }

    func clear() {
        cache.removeAllObjects()
    }
}

private struct CBZZoomablePageView: View {
    let index: Int
    let reader: CBZArchiveReader
    let cache: CBZPageImageCache
    let onTapZone: (CGFloat) -> Void

    @State private var image: UIImage?
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { val in
                                    scale = max(1.0, min(4.0, lastScale * val))
                                }
                                .onEnded { _ in
                                    if scale < 1.05 { scale = 1.0 }
                                    lastScale = scale
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scale = scale > 1.2 ? 1.0 : 2.2
                                lastScale = scale
                            }
                        }
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { loc in
                let ratio = loc.x / max(1, geo.size.width)
                onTapZone(ratio)
            }
        }
        .task(id: index) {
            if let sync = cache.imageSync(at: index) {
                image = sync
            } else {
                image = await cache.loadImage(at: index, reader: reader)
            }
        }
    }
}

private struct CBZStripImageRow: View {
    let index: Int
    let reader: CBZArchiveReader
    let cache: CBZPageImageCache

    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
            } else {
                ZStack {
                    Color.black
                    ProgressView().tint(.white)
                }
                .frame(maxWidth: .infinity, minHeight: 420)
            }
        }
        .task(id: index) {
            if let sync = cache.imageSync(at: index) {
                image = sync
            } else {
                image = await cache.loadImage(at: index, reader: reader)
            }
        }
    }
}
