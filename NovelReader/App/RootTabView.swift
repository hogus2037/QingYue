import SwiftUI

struct RootTabView: View {
    @Environment(AppContainer.self) private var container
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = RootTabView.debugInitialTab
    /// App-wide appearance mirrors the reader background theme: 夜间 → dark, everything else → light.
    @State private var prefersDark = TypographyConfig.load().theme.isDark

    #if DEBUG
    /// Launching with `--autobatch` (simulator diagnostics) opens the sources tab directly so
    /// SourcesView can kick off a batch test without any UI tapping.
    private static var debugInitialTab: Int {
        CommandLine.arguments.contains("--autobatch") ? 2 : 0
    }
    #else
    private static var debugInitialTab: Int { 0 }
    #endif

    var body: some View {
        @Bindable var container = container

        TabView(selection: $selectedTab) {
            BookshelfView()
                .tabItem {
                    Label("书架", systemImage: "books.vertical")
                }
                .tag(0)

            BrowserShellView()
                .tabItem {
                    Label("浏览器", systemImage: "safari")
                }
                .tag(1)

            SourcesView()
                .tabItem {
                    Label("书源", systemImage: "square.stack.3d.up")
                }
                .tag(2)

            NavigationStack {
                SettingsView()
            }
            .tabItem {
                Label("我的", systemImage: "person.crop.circle")
            }
            .tag(3)
        }
        .preferredColorScheme(prefersDark ? .dark : .light)
        .onReceive(NotificationCenter.default.publisher(for: .typographyConfigDidChange)) { _ in
            let dark = TypographyConfig.load().theme.isDark
            if dark != prefersDark { prefersDark = dark }
        }
        .onOpenURL { url in
            Task {
                await container.handleIncomingURL(url)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await container.drainPendingShareExtensionInbox() }
            }
        }
        .task {
            await container.drainPendingShareExtensionInbox()
        }
        .overlay(alignment: .top) {
            if let banner = container.incomingBanner {
                HStack(spacing: 8) {
                    Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(banner.isError ? .red : .green)
                    Text(banner.text)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        withAnimation { container.incomingBanner = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: container.incomingBanner?.id)
        .fullScreenCover(item: $container.activeReaderTarget) { target in
            Group {
                if target.book.isLocalPDF {
                    PDFBookReaderView(book: target.book)
                } else if target.book.isLocalCBZ {
                    CBZBookReaderView(book: target.book)
                } else {
                    ReaderContainerView(
                        book: target.book,
                        initialChapterId: target.initialChapterId
                    )
                }
            }
            .environment(container)
        }
    }
}
