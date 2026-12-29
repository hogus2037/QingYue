import SwiftUI
import WebKit

struct SourceLoginTarget: Identifiable {
    let id = UUID()
    let sourceName: String
    let loginURL: URL
}

/// Interactive WKWebView sheet for logging into book-source sites that require cookies.
/// Shares `WKWebsiteDataStore.default()` via `WebSessionManager.shared.makeSharedConfiguration()`.
struct SourceLoginSheet: View {
    @Environment(\.dismiss) private var dismiss

    let target: SourceLoginTarget
    var onFinished: (() -> Void)? = nil

    @State private var reloadTrigger = 0
    @State private var currentURLText: String = ""
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.key.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("登录完成后点右上角「完成」，Cookie 将自动保存在共享会话中供书源复用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))

                if isLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                }

                SourceLoginWebView(
                    url: target.loginURL,
                    reloadTrigger: reloadTrigger,
                    currentURLText: $currentURLText,
                    isLoading: $isLoading
                )
            }
            .navigationTitle("\(target.sourceName) · 登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        reloadTrigger += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新登录页")

                    Button("完成") {
                        onFinished?()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

private struct SourceLoginWebView: UIViewRepresentable {
    let url: URL
    let reloadTrigger: Int
    @Binding var currentURLText: String
    @Binding var isLoading: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WebSessionManager.shared.makeSharedConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.lastReloadTrigger = reloadTrigger
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadTrigger != reloadTrigger {
            context.coordinator.lastReloadTrigger = reloadTrigger
            webView.reload()
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: SourceLoginWebView
        var lastReloadTrigger = 0

        init(_ parent: SourceLoginWebView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false
            parent.currentURLText = webView.url?.absoluteString ?? ""
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}
