import SwiftUI

@main
struct NovelReaderApp: App {
    @State private var container = AppContainer()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(container)
        }
    }
}
