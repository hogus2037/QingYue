import SwiftUI

/// App-level settings: cache management, source export, and about/legal info.
/// Reached from the bookshelf toolbar gear.
struct SettingsView: View {
    @Environment(AppContainer.self) private var container

    @State private var chapterCacheBytes: Int64 = 0
    @State private var coverCacheBytes: Int64 = 0
    @State private var sourceCount = 0
    @State private var exportPayload: ExportPayload?
    @State private var confirmClearChapters = false
    @State private var confirmClearCovers = false
    @State private var statusText: String?

    private struct ExportPayload: Identifiable {
        let id = UUID()
        let json: String
    }

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = info?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image("LaunchLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 52, height: 52)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("轻阅")
                            .font(.headline)
                        Text("版本 \(versionString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }

            Section {
                NavigationLink {
                    BackupSyncView()
                } label: {
                    Label("备份与恢复（本地 / WebDAV）", systemImage: "externaldrive.badge.icloud")
                }
            } header: {
                Text("数据同步")
            } footer: {
                Text("支持完整备份书架、阅读进度、书源、净化规则与排版设置，也兼容导入 Legado 书架 / 书源 JSON。")
            }

            Section {
                LabeledContent("章节正文缓存", value: bytes(chapterCacheBytes))
                LabeledContent("封面图片缓存", value: bytes(coverCacheBytes))
                Button("清理章节缓存", role: .destructive) { confirmClearChapters = true }
                Button("清理封面缓存", role: .destructive) { confirmClearCovers = true }
            } header: {
                Text("缓存")
            } footer: {
                Text("仅清理在线书源的缓存，导入的本地 TXT / EPUB / PDF / CBZ 书籍与阅读进度不受影响。")
            }

            Section("书源") {
                LabeledContent("已导入书源", value: "\(sourceCount) 个")
                Button("导出全部书源 JSON") {
                    exportPayload = ExportPayload(json: buildExportJSON())
                }
            }

            Section("关于") {
                Link("GitHub · QingYue", destination: URL(string: "https://github.com/hogus2037/QingYue")!)
                Link("GitHub · LegadoKit", destination: URL(string: "https://github.com/hogus2037/LegadoKit")!)
                Text("轻阅（QingYue）以 GPL-3.0 开源，书源规则引擎 LegadoKit 以 MIT 开源。应用不内置任何第三方书源与小说内容，仅供个人学习使用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("我的")
        .overlay(alignment: .bottom) {
            if let statusText {
                Text(statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear(perform: reload)
        .confirmationDialog("清理全部章节正文缓存？", isPresented: $confirmClearChapters, titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                let freed = (try? container.bookRepo.clearAllChapterCaches()) ?? 0
                flash("已释放 \(bytes(freed))")
                reload()
            }
        }
        .confirmationDialog("清理全部封面缓存？", isPresented: $confirmClearCovers, titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                CoverImageCache.shared.clearAll()
                flash("封面缓存已清空，将按需重新下载")
                reload()
            }
        }
        .sheet(item: $exportPayload) { payload in
            NavigationStack {
                VStack(spacing: 16) {
                    Text("\(payload.json.count / 1024) KB · \(sourceCount) 个书源")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    ShareLink(
                        item: payload.json,
                        preview: SharePreview("轻阅书源导出.json")
                    )
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
                .padding(.top, 32)
                .navigationTitle("导出书源")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium])
        }
    }

    private func reload() {
        chapterCacheBytes = (try? container.bookRepo.totalCacheBytes()) ?? 0
        coverCacheBytes = CoverImageCache.shared.diskBytes()
        sourceCount = (try? container.sourceRepo.fetchAllSources().count) ?? 0
    }

    private func buildExportJSON() -> String {
        let sources = (try? container.sourceRepo.fetchAllSources()) ?? []
        let raws = sources.map(\.rawJson)
        return "[\(raws.joined(separator: ","))]"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func flash(_ text: String) {
        withAnimation { statusText = text }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation { statusText = nil }
        }
    }
}
