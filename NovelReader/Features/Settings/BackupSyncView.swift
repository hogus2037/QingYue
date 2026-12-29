import SwiftUI
import UniformTypeIdentifiers

struct BackupJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct BackupSyncView: View {
    @Environment(AppContainer.self) private var container

    // Local export / import
    @State private var exportDocument: BackupJSONDocument?
    @State private var exportFilename = "QingYue-backup.json"
    @State private var shareBackupURL: URL?
    @State private var showFileExporter = false
    @State private var showFileImporter = false

    // WebDAV configuration
    @State private var config: WebDAVConfig = WebDAVConfig.load()
    @State private var password: String = WebDAVKeychain.loadPassword()
    @State private var isBusy = false
    @State private var busyLabel = ""
    @State private var remoteBackups: [WebDAVBackupFile] = []
    @State private var hasLoadedRemote = false
    @State private var pendingRemoteRestore: WebDAVBackupFile?

    // Feedback
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()

    var body: some View {
        List {
            if let statusMessage {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(statusIsError ? .red : .green)
                        Text(statusMessage)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                        Spacer()
                        Button {
                            withAnimation { self.statusMessage = nil }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Button {
                    prepareLocalExport()
                } label: {
                    Label("保存完整备份到「文件」", systemImage: "folder.badge.plus")
                }
                .disabled(isBusy)

                if let shareBackupURL {
                    ShareLink(item: shareBackupURL) {
                        Label("隔空投送 / 分享备份文件", systemImage: "square.and.arrow.up")
                    }
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("从本地文件导入 / 恢复", systemImage: "square.and.arrow.down")
                }
                .disabled(isBusy)
            } header: {
                Text("本地备份")
            } footer: {
                Text("导出包含书架、阅读进度、全部书源、净化规则与排版设置（不含在线章节缓存）。也支持从微信、文件等 App 直接分享 .json / 电子书到「轻阅」导入。")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("服务器地址")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("https://dav.jianguoyun.com/dav/", text: $config.serverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("账号（邮箱 / 用户名）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("example@domain.com", text: $config.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("应用密码（存放在系统钥匙串）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("输入应用专用密码", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("云端目录名")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("QingYue", text: $config.folderName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                if config.serverURL.trimmingCharacters(in: .whitespacesAndNewlines) != WebDAVConfig.defaultNutstoreURL {
                    Button("填入坚果云默认地址") {
                        config.serverURL = WebDAVConfig.defaultNutstoreURL
                    }
                    .font(.footnote)
                }
            } header: {
                Text("WebDAV 云同步")
            } footer: {
                if let last = config.lastBackupAt {
                    Text("上次云端备份：\(Self.dateFormatter.string(from: Date(timeIntervalSince1970: last)))")
                } else {
                    Text("支持坚果云、Nextcloud、群晖、Alist 等标准 WebDAV 服务。坚果云请在网页端「安全选项」生成第三方应用密码。")
                }
            }

            Section("云端操作") {
                Button {
                    Task { await testWebDAVConnection() }
                } label: {
                    HStack {
                        Label("测试连接并保存配置", systemImage: "antenna.radiowaves.left.and.right")
                        Spacer()
                        if isBusy && busyLabel == "test" { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isBusy)

                Button {
                    Task { await uploadToWebDAV() }
                } label: {
                    HStack {
                        Label("立即备份到 WebDAV", systemImage: "icloud.and.arrow.up")
                        Spacer()
                        if isBusy && busyLabel == "upload" { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isBusy)

                Button {
                    Task { await refreshRemoteBackups() }
                } label: {
                    HStack {
                        Label(hasLoadedRemote ? "刷新云端备份列表" : "查看云端备份并恢复", systemImage: "icloud.and.arrow.down")
                        Spacer()
                        if isBusy && busyLabel == "list" { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isBusy)
            }

            if hasLoadedRemote {
                Section("云端备份文件（\(remoteBackups.count)）") {
                    if remoteBackups.isEmpty {
                        Text("云端目录暂无 .json 备份文件")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(remoteBackups) { file in
                            Button {
                                pendingRemoteRestore = file
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(file.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 8) {
                                        if let date = file.lastModified {
                                            Text(Self.dateFormatter.string(from: date))
                                        }
                                        if let size = file.size {
                                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            .disabled(isBusy)
                        }
                    }
                }
            }
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshShareBackupFile()
        }
        .fileExporter(
            isPresented: $showFileExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: exportFilename
        ) { result in
            switch result {
            case .success:
                showStatus("完整备份已导出", isError: false)
            case .failure(let error):
                showStatus("导出失败：\(error.localizedDescription)", isError: true)
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleLocalImport(result)
        }
        .confirmationDialog(
            "从云端恢复「\(pendingRemoteRestore?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingRemoteRestore != nil },
                set: { if !$0 { pendingRemoteRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("下载并恢复") {
                if let file = pendingRemoteRestore {
                    pendingRemoteRestore = nil
                    Task { await restoreFromRemote(file) }
                }
            }
            Button("取消", role: .cancel) {
                pendingRemoteRestore = nil
            }
        } message: {
            Text("恢复会合并或更新本地书架、阅读进度、书源、净化规则和排版设置。")
        }
    }

    // MARK: - Local Actions

    private func prepareLocalExport() {
        do {
            let data = try container.backupService.exportFullBackupData()
            exportFilename = container.backupService.makeDefaultBackupFilename()
            exportDocument = BackupJSONDocument(data: data)
            showFileExporter = true
        } catch {
            showStatus("生成备份失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func refreshShareBackupFile() {
        guard let data = try? container.backupService.exportFullBackupData() else { return }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(container.backupService.makeDefaultBackupFilename())
        if (try? data.write(to: tempURL, options: .atomic)) != nil {
            shareBackupURL = tempURL
        }
    }

    private func handleLocalImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            showStatus("选择文件失败：\(error.localizedDescription)", isError: true)
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let report = try container.backupService.importSmartData(data)
                container.notifyBookshelfChanged()
                showStatus(report.summaryText, isError: false)
            } catch {
                showStatus("恢复失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    // MARK: - WebDAV Actions

    private func persistCredentials() {
        config.save()
        WebDAVKeychain.savePassword(password)
    }

    private func testWebDAVConnection() async {
        persistCredentials()
        isBusy = true
        busyLabel = "test"
        defer { isBusy = false; busyLabel = "" }
        do {
            try await container.webDAVClient.testConnection(config: config, password: password)
            showStatus("WebDAV 连接成功，配置已保存", isError: false)
        } catch {
            showStatus(error.localizedDescription, isError: true)
        }
    }

    private func uploadToWebDAV() async {
        persistCredentials()
        isBusy = true
        busyLabel = "upload"
        defer { isBusy = false; busyLabel = "" }
        do {
            let data = try container.backupService.exportFullBackupData()
            let filename = container.backupService.makeDefaultBackupFilename()
            try await container.webDAVClient.uploadBackup(data: data, filename: filename, config: config, password: password)
            config.lastBackupAt = Date().timeIntervalSince1970
            config.save()
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
            showStatus("已上传至 WebDAV：\(filename)（\(sizeText)）", isError: false)
            if hasLoadedRemote {
                remoteBackups = (try? await container.webDAVClient.listBackups(config: config, password: password)) ?? remoteBackups
            }
        } catch {
            showStatus(error.localizedDescription, isError: true)
        }
    }

    private func refreshRemoteBackups() async {
        persistCredentials()
        isBusy = true
        busyLabel = "list"
        defer { isBusy = false; busyLabel = "" }
        do {
            let files = try await container.webDAVClient.listBackups(config: config, password: password)
            remoteBackups = files
            hasLoadedRemote = true
            showStatus("已拉取 \(files.count) 个云端备份文件", isError: false)
        } catch {
            showStatus(error.localizedDescription, isError: true)
        }
    }

    private func restoreFromRemote(_ file: WebDAVBackupFile) async {
        persistCredentials()
        isBusy = true
        busyLabel = "restore"
        defer { isBusy = false; busyLabel = "" }
        do {
            let data = try await container.webDAVClient.downloadBackup(file: file, config: config, password: password)
            let report = try container.backupService.importSmartData(data)
            container.notifyBookshelfChanged()
            showStatus(report.summaryText, isError: false)
        } catch {
            showStatus("云端恢复失败：\(error.localizedDescription)", isError: true)
        }
    }

    private func showStatus(_ text: String, isError: Bool) {
        withAnimation {
            statusMessage = text
            statusIsError = isError
        }
    }
}
