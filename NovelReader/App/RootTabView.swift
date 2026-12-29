import SwiftUI

struct RootTabView: View {
    @Environment(AppContainer.self) private var container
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
