import SwiftUI
import UIKit
import WebKit

struct ReaderContainerView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.scenePhase) private var scenePhase
    let book: BookRecord
    let initialChapterId: String?

    @State private var scrollOffset: CGFloat = 0
    @State private var scrollContentHeight: CGFloat = 0
    @State private var lastViewportHeight: CGFloat = 0

    @State private var viewModel: ReaderViewModel?
    @State private var showHUD = false
    @State private var showTOC = false
    @State private var showSettings = false
    @State private var showChangeSource = false
    @State private var tocReversed = false
    @State private var tocSearchText = ""
    @State private var isEditingTOC = false
    @State private var selectedTOCChapterIds: Set<String> = []
    @State private var tocDeleteConfirmTitle = ""
    @State private var tocDeleteConfirmIds: [String] = []
    @State private var showTOCDeleteConfirm = false
    @State private var showExitAddBookshelfAlert = false
    @State private var openSourceWebURL: URL?

    var body: some View {
        ZStack {
            if let vm = viewModel {
                readerBody(vm: vm)
            } else {
                ProgressView("准备阅读器…")
            }
        }
        .statusBarHidden(!showHUD && !showSettings)
        .task {
            if viewModel == nil {
                let vm = ReaderViewModel(
                    book: book,
                    bookRepo: container.bookRepo,
                    sourceRepo: container.sourceRepo,
                    contentService: container.contentService,
                    preloadScheduler: container.preloadScheduler
                )
                viewModel = vm
                syncIdleTimer()
                await vm.start(initialChapterId: initialChapterId)
            } else {
                syncIdleTimer()
            }
        }
        .onChange(of: viewModel?.config.keepScreenAwake) { _, _ in
            syncIdleTimer()
        }
        .onChange(of: viewModel?.isAutoPaging) { _, _ in
            syncIdleTimer()
        }
        .onChange(of: scenePhase) { _, _ in
            syncIdleTimer()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            viewModel?.stopPreloading()
        }
    }

    private func syncIdleTimer() {
        let shouldStayAwake = scenePhase == .active
            && ((viewModel?.config.keepScreenAwake ?? false) || (viewModel?.isAutoPaging ?? false))
        UIApplication.shared.isIdleTimerDisabled = shouldStayAwake
    }

    @ViewBuilder
    private func readerBody(vm: ReaderViewModel) -> some View {
        @Bindable var vm = vm
        let theme = vm.config.theme

        ZStack {
            theme.backgroundColor
                .ignoresSafeArea()

            GeometryReader { proxy in
                ZStack {
                    theme.backgroundColor

                    if let layout = vm.layout {
                        if vm.config.pageTurnStyle == .scroll {
                            scrollModeView(vm: vm, layout: layout)
                        } else {
                            PagedReaderContainer(
                                layout: layout,
                                previousLayout: vm.previousLayout,
                                nextLayout: vm.nextLayout,
                                bookTitle: book.title,
                                theme: theme,
                                pageTurnStyle: vm.config.pageTurnStyle,
                                hasPreviousChapter: vm.hasPreviousChapter,
                                hasNextChapter: vm.hasNextChapter,
                                pageResetToken: vm.pageResetToken,
                                suppressTapUntil: vm.suppressTapUntil,
                                currentPageIndex: $vm.currentPageIndex,
                                onTapCenter: {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        if showSettings {
                                            showSettings = false
                                        } else {
                                            showHUD.toggle()
                                        }
                                    }
                                },
                                onUserInteraction: {
                                    if showHUD || showSettings {
                                        withAnimation(.easeInOut(duration: 0.15)) {
                                            showHUD = false
                                            showSettings = false
                                        }
                                    }
                                },
                                onCommitAdjacentChapter: { chapterId, pageIndex in
                                    vm.commitAdjacentChapter(chapterId: chapterId, pageIndex: pageIndex)
                                },
                                onRequestPreviousChapter: {
                                    Task { await vm.goPreviousChapter(jumpToLastPage: true) }
                                },
                                onRequestNextChapter: {
                                    Task { await vm.goNextChapter() }
                                }
                            )
                            .id(vm.config.pageTurnStyle)
                            .overlay {
                                fixedReaderChrome(vm: vm, layout: layout, theme: theme)
                            }
                        }
                    } else if let error = vm.errorMessage {
                        VStack(spacing: 16) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.largeTitle)
                                .foregroundStyle(.orange)
                            Text(error)
                                .font(.body)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(theme.textColor)
                                .padding(.horizontal, 28)
                            HStack(spacing: 12) {
                                Button("重试") {
                                    Task { await vm.retryFailedChapter() }
                                }
                                .buttonStyle(.borderedProminent)
                                if vm.book.sourceId != "builtin" {
                                    Button("换源") {
                                        showChangeSource = true
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                }
                                Button("返回书架") {
                                    container.closeReader()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text(vm.isLoading ? "正在加载章节…" : "正在排版…")
                                .font(.subheadline)
                                .foregroundStyle(theme.secondaryTextColor)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showHUD.toggle()
                            }
                        }
                    }
                }
                .onAppear {
                    vm.updateViewportSize(proxy.size)
                }
                .onChange(of: proxy.size) { _, newSize in
                    vm.updateViewportSize(newSize)
                }
            }

            // Subtle floating indicator while loading next/prev chapter over existing page
            if vm.isLoading && vm.layout != nil {
                VStack {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在加载章节…")
                            .font(.caption)
                            .foregroundStyle(theme.hudPrimaryTextColor)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(theme.hudSurfaceColor.opacity(0.95), in: Capsule())
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                    .padding(.top, 14)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            // Non-blocking error banner if a chapter turn failed while current page is still visible
            if let error = vm.errorMessage, vm.layout != nil, !showHUD, !showSettings {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(theme.hudPrimaryTextColor)
                            .lineLimit(2)
                        Spacer()
                        if vm.book.sourceId != "builtin" {
                            Button("换源") {
                                showChangeSource = true
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        }
                        Button("重试") {
                            Task { await vm.retryFailedChapter() }
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.hudAccentColor)
                        Button {
                            vm.errorMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundStyle(theme.hudSecondaryTextColor)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(theme.hudSurfaceColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 22)
                }
            }

            // Toast pill (e.g., "已是最后一章", "已开启自动翻页")
            if let toast = vm.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, (showHUD || showSettings) ? 190 : 48)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            // Qidian-style HUD overlay
            if showHUD && !showSettings {
                qidianHUDOverlay(vm: vm)
                    .transition(.opacity)
            }

            // Qidian-style inline bottom settings panel (keeps upper text visible for live preview)
            if showSettings {
                VStack(spacing: 0) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showSettings = false
                            }
                        }

                    ReaderSettingsSheet(
                        config: $vm.config,
                        onUpdate: { mutate in
                            vm.updateConfig(mutate)
                        },
                        onDismiss: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showSettings = false
                            }
                        },
                        theme: theme
                    )
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(isPresented: $showTOC) {
            tocSheet(vm: vm)
        }
        .sheet(isPresented: $showChangeSource) {
            ChangeSourceSheet(
                book: vm.book,
                currentSourceId: vm.book.sourceId,
                currentSourceName: vm.sourceRecord?.name ?? "当前书源",
                initialVariants: container.cachedSearchVariants[vm.book.id] ?? [],
                theme: theme,
                onSelectVariant: { variant, allVariants in
                    container.cachedSearchVariants[vm.book.id] = allVariants
                    showChangeSource = false
                    showHUD = false
                    Task {
                        _ = await vm.switchSource(to: variant)
                    }
                }
            )
            .environment(container)
        }
        .onChange(of: vm.challengeURL) { _, newURL in
            if newURL != nil {
                if showTOC { showTOC = false }
                if showChangeSource { showChangeSource = false }
            }
        }
        .sheet(item: Binding(
            get: { openSourceWebURL.map { ChallengeItem(url: $0) } },
            set: { if $0 == nil { openSourceWebURL = nil } }
        )) { item in
            NavigationStack {
                InteractiveChallengeWebView(url: item.url)
                    .navigationTitle("原网页")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { openSourceWebURL = nil }
                        }
                    }
            }
        }
        .sheet(item: Binding(
            get: { vm.challengeURL.map { ChallengeItem(url: $0) } },
            set: {
                if $0 == nil {
                    vm.suppressTapUntil = Date().addingTimeInterval(0.75)
                    vm.challengeURL = nil
                }
            }
        )) { item in
            ChallengeVerificationSheet(url: item.url) {
                vm.suppressTapUntil = Date().addingTimeInterval(0.75)
                Task { await vm.retryAfterChallenge() }
            }
        }
        .alert(
            "将《\(vm.config.enableT2S ? TextCleaner.convertTraditionalToSimplified(vm.book.title) : vm.book.title)》加入书架？",
            isPresented: $showExitAddBookshelfAlert
        ) {
            Button("加入书架") {
                vm.addToBookshelf()
                container.closeReader()
            }
            Button("不加入，直接退出", role: .destructive) {
                vm.discardTrialBook()
                container.closeReader()
            }
            Button("继续试读", role: .cancel) {}
        } message: {
            Text("当前为试读模式。加入书架后将保存阅读进度并支持追更提醒。")
        }
    }

    private func scrollModeView(vm: ReaderViewModel, layout: ChapterLayout) -> some View {
        let theme = vm.config.theme
        let displayBody = vm.config.enableT2S
            ? TextCleaner.convertTraditionalToSimplified(vm.currentBodyText)
            : vm.currentBodyText
        let paragraphs = displayBody.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let scrollable = scrollContentHeight > 1 && scrollContentHeight > lastViewportHeight
        let percent = scrollable
            ? min(max(scrollOffset / max(1, scrollContentHeight - lastViewportHeight), 0), 1)
            : 0

        return GeometryReader { outer in
            ScrollView {
                // Lazy so a 3000-paragraph chapter does not build every Text up front.
                LazyVStack(alignment: .leading, spacing: vm.config.paragraphSpacing) {
                    Text(layout.chapterTitle)
                        .font(.system(size: vm.config.fontSize + 5, weight: .semibold))
                        .foregroundStyle(theme.textColor)
                        .padding(.bottom, 8)

                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                        Text("　　" + para)
                            .font(.system(size: vm.config.fontSize))
                            .lineSpacing(vm.config.lineSpacing)
                            .foregroundStyle(theme.textColor)
                    }

                    HStack {
                        Button("上一章") {
                            Task { await vm.goPreviousChapter() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(!vm.hasPreviousChapter)
                        Spacer()
                        Button("下一章") {
                            Task { await vm.goNextChapter() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.hudAccentColor)
                        .disabled(!vm.hasNextChapter)
                    }
                    .padding(.top, 24)
                }
                .padding(.horizontal, vm.config.horizontalMargin)
                .padding(.vertical, 36)
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .preference(key: ScrollOffsetPreferenceKey.self, value: -proxy.frame(in: .named("readerScroll")).minY)
                            .preference(key: ScrollSizePreferenceKey.self, value: proxy.size.height)
                    }
                }
            }
            .coordinateSpace(name: "readerScroll")
            .onPreferenceChange(ScrollOffsetPreferenceKey.self) { scrollOffset = $0 }
            .onPreferenceChange(ScrollSizePreferenceKey.self) { scrollContentHeight = $0 }
            .onAppear { lastViewportHeight = outer.size.height }
            .onChange(of: outer.size.height) { _, h in lastViewportHeight = h }
            .overlay(alignment: .bottomTrailing) {
                if scrollable {
                    Text("\(Int((percent * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(theme.hudSurfaceColor.opacity(0.92), in: Capsule())
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                        .padding(.trailing, 16)
                        .padding(.bottom, 18)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            // Same tap-zone contract as paged mode: left/right edges turn chapters, center toggles HUD.
            .onTapGesture(coordinateSpace: .local) { location in
                let ratio = location.x / max(1, outer.size.width)
                if ratio < 0.25 {
                    Task { await vm.goPreviousChapter(jumpToLastPage: true) }
                } else if ratio > 0.75 {
                    Task { await vm.goNextChapter() }
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showHUD.toggle()
                    }
                }
            }
        }
    }

    // MARK: - Qidian-Style HUD

    private func qidianHUDOverlay(vm: ReaderViewModel) -> some View {
        let theme = vm.config.theme

        return VStack(spacing: 0) {
            // Top bar (Qidian clean light bar with thin chevron and right action icons)
            HStack(spacing: 14) {
                Button {
                    if vm.book.inBookshelf {
                        container.closeReader()
                    } else {
                        showExitAddBookshelfAlert = true
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 34, height: 34)
                }

                Spacer()

                if !vm.book.inBookshelf {
                    Button {
                        vm.addToBookshelf()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .semibold))
                            Text("加书架")
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(theme.hudAccentColor, in: Capsule())
                    }
                }

                if vm.book.sourceId != "builtin" && vm.book.sourceId != "local" {
                    Button {
                        showChangeSource = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 14, weight: .regular))
                            Text("换源")
                                .font(.system(size: 13))
                        }
                        .foregroundStyle(theme.hudPrimaryTextColor)
                    }
                }

                if let ch = vm.currentChapter, let url = URL(string: ch.url), url.scheme?.hasPrefix("http") == true {
                    Button {
                        openSourceWebURL = url
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "safari")
                                .font(.system(size: 15, weight: .regular))
                            Text("原页")
                                .font(.system(size: 13))
                        }
                        .foregroundStyle(theme.hudPrimaryTextColor)
                    }
                }

                Menu {
                    if vm.book.sourceId != "builtin" && vm.book.sourceId != "local" {
                        Button {
                            Task { await vm.reloadCurrentChapter() }
                        } label: {
                            Label("重新抓取本章", systemImage: "arrow.clockwise")
                        }
                        Button {
                            showChangeSource = true
                        } label: {
                            Label("切换书源（当前：\(vm.sourceRecord?.name ?? "未知")）", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    Button {
                        vm.updateConfig { $0.enableT2S.toggle() }
                    } label: {
                        Label(vm.config.enableT2S ? "切回原文繁体" : "开启繁转简", systemImage: "character.book.closed")
                    }
                    Button {
                        vm.updateConfig { $0.keepScreenAwake.toggle() }
                        vm.showToast(vm.config.keepScreenAwake ? "已开启屏幕常亮" : "已恢复系统自动熄屏")
                    } label: {
                        Label(
                            vm.config.keepScreenAwake ? "关闭屏幕常亮" : "保持屏幕常亮",
                            systemImage: vm.config.keepScreenAwake ? "sun.max.fill" : "sun.max"
                        )
                    }
                    Button {
                        vm.toggleAutoPaging()
                        if vm.isAutoPaging { showHUD = false }
                    } label: {
                        Label(vm.isAutoPaging ? "停止自动翻页" : "开启自动翻页", systemImage: "play.circle")
                    }
                    if let ch = vm.currentChapter {
                        Text("本章 \(ch.wordCount) 字")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 32, height: 32)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(
                theme.hudSurfaceColor
                    .ignoresSafeArea(edges: .top)
            )
            .overlay(alignment: .bottom) {
                Divider().opacity(theme.isDark ? 0.25 : 0.4)
            }

            // Middle dismiss area (shows floating circular auto-turn badge like Qidian's right "听" button)
            ZStack(alignment: .bottomTrailing) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = false
                        }
                    }

                // Floating circular quick-toggle for Auto Page Turn (visual echo of Qidian's circular floating badge)
                Button {
                    vm.toggleAutoPaging()
                    if vm.isAutoPaging {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showHUD = false
                        }
                    }
                } label: {
                    VStack(spacing: 1) {
                        Text(vm.isAutoPaging ? "停" : "自动")
                            .font(.system(size: vm.isAutoPaging ? 17 : 13, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(
                        Circle()
                            .fill(vm.isAutoPaging ? theme.hudAccentColor : Color(white: 0.34))
                            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    )
                }
                .padding(.trailing, 18)
                .padding(.bottom, 16)
            }

            // Bottom panel (Qidian 3-tier layout: 3 pills -> thick progress slider -> 4 bottom icons)
            VStack(spacing: 18) {
                // Tier 1: 3 warm rounded pills
                HStack(spacing: 12) {
                    qidianPillButton(
                        icon: "character.book.closed",
                        title: vm.config.enableT2S ? "已转简体" : "原文繁体",
                        active: vm.config.enableT2S,
                        theme: theme
                    ) {
                        vm.updateConfig { $0.enableT2S.toggle() }
                    }

                    qidianPillButton(
                        icon: vm.isAutoPaging ? "pause.circle" : "play.circle",
                        title: vm.isAutoPaging ? "自动中" : "自动翻页",
                        active: vm.isAutoPaging,
                        theme: theme
                    ) {
                        vm.toggleAutoPaging()
                        if vm.isAutoPaging {
                            withAnimation(.easeInOut(duration: 0.18)) { showHUD = false }
                        }
                    }

                    qidianPillButton(
                        icon: "book.pages",
                        title: vm.config.pageTurnStyle.displayName,
                        active: false,
                        theme: theme
                    ) {
                        let all = PageTurnStyle.allCases
                        if let idx = all.firstIndex(of: vm.config.pageTurnStyle) {
                            let next = all[(idx + 1) % all.count]
                            vm.updateConfig { $0.pageTurnStyle = next }
                        }
                    }
                }
                .padding(.horizontal, 16)

                // Tier 2: < 上一章   [====O====]   下一章 >
                HStack(spacing: 14) {
                    Button {
                        Task { await vm.goPreviousChapter() }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .medium))
                            Text("上一章")
                                .font(.system(size: 13))
                        }
                        .foregroundStyle(vm.hasPreviousChapter ? theme.hudPrimaryTextColor : theme.hudSecondaryTextColor.opacity(0.45))
                    }
                    .disabled(!vm.hasPreviousChapter)

                    QidianThickSlider(
                        value: Binding(
                            get: { Double(vm.currentPageIndex) },
                            set: { vm.currentPageIndex = Int($0.rounded()) }
                        ),
                        maxValue: Double(max(1, (vm.layout?.pageCount ?? 1) - 1)),
                        trackColor: theme.hudTrackBackground,
                        thumbColor: theme.isDark ? Color(white: 0.85) : .white
                    )
                    .frame(height: 26)
                    .disabled((vm.layout?.pageCount ?? 1) <= 1)

                    Button {
                        Task { await vm.goNextChapter() }
                    } label: {
                        HStack(spacing: 3) {
                            Text("下一章")
                                .font(.system(size: 13))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(vm.hasNextChapter ? theme.hudPrimaryTextColor : theme.hudSecondaryTextColor.opacity(0.45))
                    }
                    .disabled(!vm.hasNextChapter)
                }
                .padding(.horizontal, 16)

                // Tier 3: 4 evenly spaced thin-line icons (目录 / 章节信息 / 夜间 / 设置)
                HStack(spacing: 0) {
                    qidianTabButton(
                        icon: "list.bullet",
                        title: "目录",
                        badge: vm.chapters.count > 1 ? "\(vm.chapters.count)" : nil,
                        theme: theme
                    ) {
                        showTOC = true
                        vm.ensureTocLoadedWhenOpeningSheet()
                    }

                    qidianTabButton(
                        icon: "arrow.triangle.2.circlepath",
                        title: "刷新",
                        badge: nil,
                        theme: theme
                    ) {
                        Task { await vm.reloadCurrentChapter() }
                    }

                    qidianTabButton(
                        icon: theme.isDark ? "sun.max" : "moon",
                        title: theme.isDark ? "日间" : "夜间",
                        badge: nil,
                        theme: theme
                    ) {
                        vm.updateConfig {
                            $0.theme = ($0.theme == .oledDark) ? .warmPaper : .oledDark
                        }
                    }

                    qidianTabButton(
                        icon: "gearshape",
                        title: "设置",
                        badge: nil,
                        theme: theme
                    ) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showHUD = false
                            showSettings = true
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .padding(.top, 18)
            .padding(.bottom, 16)
            .background(
                theme.hudSurfaceColor
                    .shadow(color: .black.opacity(theme.isDark ? 0.35 : 0.06), radius: 10, y: -3)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    private func qidianPillButton(
        icon: String,
        title: String,
        active: Bool,
        theme: ReaderTheme,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .regular))
                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? theme.hudAccentColor : theme.hudPrimaryTextColor)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(theme.hudPillBackground, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func qidianTabButton(
        icon: String,
        title: String,
        badge: String?,
        theme: ReaderTheme,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(width: 28, height: 24)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(theme.hudSecondaryTextColor)
                            .offset(x: 16, y: -4)
                    }
                }
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(theme.hudSecondaryTextColor)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    /// Fixed top header & bottom status bar (time + chapter progress) that stay rock-solid during page turns.
    private func fixedReaderChrome(vm: ReaderViewModel, layout: ChapterLayout, theme: ReaderTheme) -> some View {
        // Stable header: always the chapter title (book title only as fallback), so it never jumps on page 1.
        let rawHeader = layout.chapterTitle.isEmpty ? vm.book.title : layout.chapterTitle
        let headerTitle = vm.config.enableT2S
            ? TextCleaner.convertTraditionalToSimplified(rawHeader)
            : rawHeader
        let percent = Int((layout.progressFraction(forPageIndex: vm.currentPageIndex) * 100).rounded())
        let headerY = max(4, layout.contentRect.minY - 22)
        let footerY = layout.contentRect.maxY + 6

        return ZStack(alignment: .topLeading) {
            // Fixed Top Header
            Text(headerTitle)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.secondaryTextColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: layout.contentRect.width, height: 18, alignment: .leading)
                .offset(x: layout.contentRect.minX, y: headerY)

            // Fixed Bottom Status Bar (live clock on left, page & progress on right)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                HStack(spacing: 8) {
                    Text(Self.clockFormatter.string(from: context.date))
                        .monospacedDigit()
                    if let curIdx = vm.chapters.firstIndex(where: { $0.id == vm.currentChapter?.id }),
                       vm.chapters.count > 1 {
                        Text("\(curIdx + 1)/\(vm.chapters.count)章")
                            .monospacedDigit()
                    }
                    Spacer()
                    Text("\(vm.currentPageIndex + 1)/\(max(1, layout.pageCount))  \(percent)%")
                        .monospacedDigit()
                }
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(theme.secondaryTextColor)
                .frame(width: layout.contentRect.width, height: 16)
                .offset(x: layout.contentRect.minX, y: footerY)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func tocSheet(vm: ReaderViewModel) -> some View {
        let theme = vm.config.theme
        let ordered = tocReversed ? Array(vm.chapters.reversed()) : vm.chapters
        let keyword = tocSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayChapters = keyword.isEmpty ? ordered : ordered.filter { ch in
            let title = vm.config.enableT2S ? TextCleaner.convertTraditionalToSimplified(ch.title) : ch.title
            return title.localizedCaseInsensitiveContains(keyword) || ch.title.localizedCaseInsensitiveContains(keyword)
        }
        let allVisibleSelected = !displayChapters.isEmpty && displayChapters.allSatisfy { selectedTOCChapterIds.contains($0.id) }

        return NavigationStack {
            VStack(spacing: 0) {
                if vm.isLoadingToc {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在抓取全书完整目录…")
                            .font(.caption)
                            .foregroundStyle(theme.hudSecondaryTextColor)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(theme.hudPillBackground)
                }

                ScrollViewReader { scrollProxy in
                    List(displayChapters) { chapter in
                        let isCurrent = chapter.id == vm.currentChapter?.id
                        let isSelected = selectedTOCChapterIds.contains(chapter.id)
                        let ascIndex = vm.chapters.firstIndex(where: { $0.id == chapter.id })
                        let trailingCount = ascIndex.map { max(0, vm.chapters.count - 1 - $0) } ?? 0

                        Button {
                            if isEditingTOC {
                                if isSelected {
                                    selectedTOCChapterIds.remove(chapter.id)
                                } else {
                                    selectedTOCChapterIds.insert(chapter.id)
                                }
                            } else {
                                showTOC = false
                                showHUD = false
                                Task {
                                    await vm.loadChapter(chapter, targetCharOffset: 0, jumpToLastPage: false)
                                }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                if isEditingTOC {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 18))
                                        .foregroundStyle(isSelected ? theme.hudAccentColor : theme.hudSecondaryTextColor)
                                }
                                Text(vm.config.enableT2S ? TextCleaner.convertTraditionalToSimplified(chapter.title) : chapter.title)
                                    .font(.system(size: 15, weight: isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                    .lineLimit(1)
                                Spacer()
                                if isCurrent {
                                    Text("当前")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(theme.hudAccentColor)
                                } else if chapter.isCached {
                                    Text("已缓存")
                                        .font(.caption2)
                                        .foregroundStyle(theme.hudSecondaryTextColor)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .listRowBackground(theme.hudSurfaceColor)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !isEditingTOC {
                                Button(role: .destructive) {
                                    Task { await vm.deleteChapters(ids: [chapter.id]) }
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                        .contextMenu {
                            Button(role: .destructive) {
                                Task { await vm.deleteChapters(ids: [chapter.id]) }
                            } label: {
                                Label("删除本章", systemImage: "trash")
                            }
                            if let ascIndex, trailingCount > 0 {
                                Button(role: .destructive) {
                                    let ids = vm.chapters[(ascIndex + 1)...].map(\.id)
                                    tocDeleteConfirmTitle = "删除「\(chapter.title)」之后的全部 \(ids.count) 章？"
                                    tocDeleteConfirmIds = ids
                                    showTOCDeleteConfirm = true
                                } label: {
                                    Label("删除此章之后全部（\(trailingCount) 章）", systemImage: "trash.slash")
                                }
                            }
                            if let ascIndex, ascIndex > 0 {
                                Button(role: .destructive) {
                                    let ids = vm.chapters[..<ascIndex].map(\.id)
                                    tocDeleteConfirmTitle = "删除「\(chapter.title)」之前的全部 \(ids.count) 章？"
                                    tocDeleteConfirmIds = ids
                                    showTOCDeleteConfirm = true
                                } label: {
                                    Label("删除此章之前全部（\(ascIndex) 章）", systemImage: "arrow.up.trash")
                                }
                            }
                        }
                        .id(chapter.id)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(theme.hudSurfaceColor)
                    .onAppear {
                        if let currentId = vm.currentChapter?.id {
                            DispatchQueue.main.async {
                                scrollProxy.scrollTo(currentId, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: vm.chapters.count) { _, _ in
                        if !isEditingTOC, let currentId = vm.currentChapter?.id {
                            scrollProxy.scrollTo(currentId, anchor: .center)
                        }
                    }
                }

                if isEditingTOC {
                    HStack(spacing: 14) {
                        Button(allVisibleSelected ? "取消全选" : "全选(\(displayChapters.count))") {
                            if allVisibleSelected {
                                for ch in displayChapters { selectedTOCChapterIds.remove(ch.id) }
                            } else {
                                for ch in displayChapters { selectedTOCChapterIds.insert(ch.id) }
                            }
                        }
                        .font(.footnote.weight(.medium))

                        Spacer()

                        Button("删除所选（\(selectedTOCChapterIds.count)）", role: .destructive) {
                            let ids = Array(selectedTOCChapterIds)
                            if ids.count == 1 {
                                selectedTOCChapterIds.removeAll()
                                Task { await vm.deleteChapters(ids: ids) }
                            } else {
                                tocDeleteConfirmTitle = "确认删除选中的 \(ids.count) 个目录章节？"
                                tocDeleteConfirmIds = ids
                                showTOCDeleteConfirm = true
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .disabled(selectedTOCChapterIds.isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(theme.hudSurfaceColor)
                    .overlay(alignment: .top) { Divider() }
                }
            }
            .searchable(text: $tocSearchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索章节名或章号")
            .navigationTitle("目录（共 \(vm.chapters.count) 章）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 12) {
                        Button(tocReversed ? "正序" : "倒序") {
                            tocReversed.toggle()
                        }
                        Button(isEditingTOC ? "完成" : "管理") {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                isEditingTOC.toggle()
                                if !isEditingTOC { selectedTOCChapterIds.removeAll() }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if vm.book.sourceId != "builtin" && !isEditingTOC {
                            Button {
                                Task { await vm.refreshFullTocAndMetadata(silent: false) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .disabled(vm.isLoadingToc)
                        }
                        Button("关闭") {
                            isEditingTOC = false
                            selectedTOCChapterIds.removeAll()
                            showTOC = false
                        }
                    }
                }
            }
            .confirmationDialog(tocDeleteConfirmTitle, isPresented: $showTOCDeleteConfirm, titleVisibility: .visible) {
                Button("确认删除（\(tocDeleteConfirmIds.count) 章）", role: .destructive) {
                    let ids = tocDeleteConfirmIds
                    tocDeleteConfirmIds = []
                    selectedTOCChapterIds.subtract(ids)
                    Task { await vm.deleteChapters(ids: ids) }
                }
                Button("取消", role: .cancel) {
                    tocDeleteConfirmIds = []
                }
            }
            .onDisappear {
                isEditingTOC = false
                selectedTOCChapterIds.removeAll()
            }
        }
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }
}

/// Qidian-style thick rounded progress slider with floating white circular thumb.
private struct QidianThickSlider: View {
    @Binding var value: Double
    let maxValue: Double
    let trackColor: Color
    let thumbColor: Color

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let thumbSize: CGFloat = 22
            let usable = max(1, width - thumbSize)
            let progress = maxValue > 0 ? min(1, max(0, value / maxValue)) : 0
            let thumbX = progress * usable

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(trackColor)
                    .frame(height: 15)

                Circle()
                    .fill(thumbColor)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                    .offset(x: thumbX)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard maxValue > 0 else { return }
                        let ratio = min(1, max(0, (drag.location.x - thumbSize / 2) / usable))
                        let newVal = (ratio * maxValue).rounded()
                        if newVal != value {
                            value = newVal
                        }
                    }
            )
        }
    }
}

private struct ChallengeItem: Identifiable {
    var id: String { url.absoluteString }
    let url: URL
}

/// Interactive visible WebView sheet so the user manually completes Cloudflare verification.
/// Automatically dismisses and resumes reading once the user finishes verification and normal page content loads.
struct ChallengeVerificationSheet: View {
    let url: URL
    let onVerified: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hasCompleted = false
    @State private var statusBanner = "请在下方手动完成人机验证，验证通过后将自动关闭并返回。"
    @State private var reloadTrigger = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if hasCompleted {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Text(statusBanner)
                        .font(.footnote)
                        .foregroundStyle(hasCompleted ? .green : .secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.secondarySystemBackground))

                InteractiveChallengeWebView(
                    url: WebSessionManager.sanitizedChallengeURL(url),
                    reloadTrigger: reloadTrigger,
                    onPassed: {
                        completeIfNeeded()
                    }
                )
            }
            .navigationTitle("完成人机验证")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                WebSessionManager.shared.beginInteractiveChallenge()
            }
            .onDisappear {
                WebSessionManager.shared.endInteractiveChallenge()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        reloadTrigger += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新验证页")

                    Button("继续") {
                        completeIfNeeded()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private func completeIfNeeded() {
        guard !hasCompleted else { return }
        hasCompleted = true
        statusBanner = "验证已通过，正在返回…"
        Task {
            // Brief delay so WKWebsiteDataStore flushes the newly issued session cookie
            try? await Task.sleep(for: .milliseconds(350))
            dismiss()
            onVerified()
        }
    }
}

/// Defers the initial `WKWebView.load` until the view is attached to a window with a non-zero
/// layout size, preventing Cloudflare Turnstile from running environment checks in a `0x0` viewport
/// (which triggers "Incompatible browser extension or network configuration" until CF auto-reloads).
private final class ChallengeHostingWebView: WKWebView {
    private var pendingInitialURL: URL?

    func scheduleInitialLoad(_ url: URL) {
        pendingInitialURL = url
        startInitialLoadIfReady()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        startInitialLoadIfReady()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        startInitialLoadIfReady()
    }

    private func startInitialLoadIfReady() {
        guard let url = pendingInitialURL,
              window != nil,
              bounds.width >= 100,
              bounds.height >= 100 else {
            return
        }
        pendingInitialURL = nil
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        load(req)
    }
}

private struct InteractiveChallengeWebView: UIViewRepresentable {
    let url: URL
    var reloadTrigger: Int = 0
    var onPassed: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(targetHost: url.host?.lowercased(), initialReloadTrigger: reloadTrigger, onPassed: onPassed)
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = ChallengeHostingWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 760),
            configuration: WebSessionManager.shared.makeSharedConfiguration()
        )
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scheduleInitialLoad(url)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onPassed = onPassed
        if reloadTrigger != context.coordinator.lastReloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            context.coordinator.resetPassState()
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            uiView.load(req)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let targetHost: String?
        var lastReloadTrigger: Int
        var onPassed: (() -> Void)?
        private var didTriggerPass = false

        init(targetHost: String?, initialReloadTrigger: Int, onPassed: (() -> Void)?) {
            self.targetHost = targetHost
            self.lastReloadTrigger = initialReloadTrigger
            self.onPassed = onPassed
        }

        func resetPassState() {
            didTriggerPass = false
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard onPassed != nil, !didTriggerPass else { return }
            guard let currentURL = webView.url,
                  let scheme = currentURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }

            // Ensure we are back on the target site (not an intermediate challenge host)
            if let targetHost, let curHost = currentURL.host?.lowercased() {
                let sameSite = curHost == targetHost
                    || curHost.hasSuffix("." + targetHost)
                    || targetHost.hasSuffix("." + curHost)
                guard sameSite else { return }
            }

            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView, !self.didTriggerPass else { return }
                guard let html = try? await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String else {
                    return
                }
                guard html.count > 1200,
                      !HTTPExecutor.looksLikeCloudflareChallenge(html: html),
                      !HTTPExecutor.looksLikeHardBlock(html: html) else {
                    return
                }
                self.didTriggerPass = true
                self.onPassed?()
            }
        }
    }
}

private struct ScrollOffsetPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct ScrollSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
