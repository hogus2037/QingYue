import BookFormatKit
import Foundation

enum IncomingURLOutcome: Sendable {
    case importedBook(BookRecord)
    case importedBackup(BackupImportReport)
    case failed(String)
}

/// Handles files shared into QingYue via iOS "Open In / Share Sheet" (`CFBundleDocumentTypes`)
/// as well as `qingyue://import?url=...` deep links.
enum IncomingURLHandler {

    static func handle(
        url: URL,
        bookRepo: BookRepository,
        backupService: BackupService
    ) async -> IncomingURLOutcome {
        if url.isFileURL {
            return handleFileURL(url, bookRepo: bookRepo, backupService: backupService)
        }

        if url.scheme?.lowercased() == "qingyue" {
            return await handleCustomScheme(url, backupService: backupService)
        }

        return .failed("不支持的打开链接：\(url.absoluteString)")
    }

    // MARK: - File Open-In

    private static func handleFileURL(
        _ url: URL,
        bookRepo: BookRepository,
        backupService: BackupService
    ) -> IncomingURLOutcome {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
            cleanupInboxCopyIfNeeded(url)
        }

        let ext = url.pathExtension.lowercased()
        do {
            // Apple Books sometimes shares user-imported EPUBs as an unzipped directory bundle.
            // Package directory entries in memory so `EPUBBookParser` / `CBZBookParser` can ingest them seamlessly.
            var isDir: ObjCBool = false
            let data: Data
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                data = try packageDirectoryAsZip(at: url)
            } else {
                data = try Data(contentsOf: url)
            }

            if ext == "json" {
                let report = try backupService.importSmartData(data)
                return .importedBackup(report)
            }

            // Support .txt / .text / .epub / .pdf / .cbz (and magic-byte sniffed files)
            if ["txt", "text", "epub", "pdf", "cbz", ""].contains(ext) {
                let book = try LocalBookImporter.importData(data, filename: url.lastPathComponent, bookRepo: bookRepo)
                return .importedBook(book)
            }

            // Last-chance JSON check if another app stripped .json extension
            if let trimmedFirst = data.first(where: { ![0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }),
               trimmedFirst == UInt8(ascii: "{") || trimmedFirst == UInt8(ascii: "[") {
                if let report = try? backupService.importSmartData(data) {
                    return .importedBackup(report)
                }
            }

            return .failed("暂不支持 .\(ext) 文件，目前支持 TXT、EPUB、PDF、CBZ 和 JSON（书源/备份）")
        } catch {
            return .failed("导入「\(url.lastPathComponent)」失败：\(error.localizedDescription)")
        }
    }

    private static func packageDirectoryAsZip(at dirURL: URL) throws -> Data {
        let fm = FileManager.default
        let basePath = dirURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw BookFormatError.invalidArchive("无法读取共享目录内容")
        }

        var entries: [(path: String, data: Data)] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            var rel = fullPath.hasPrefix(basePath) ? String(fullPath.dropFirst(basePath.count)) : fileURL.lastPathComponent
            if rel.hasPrefix("/") { rel.removeFirst() }
            if let fileData = try? Data(contentsOf: fileURL) {
                entries.append((rel, fileData))
            }
        }
        guard !entries.isEmpty else {
            throw BookFormatError.emptyContent
        }
        return MinimalZipArchive.buildStoreArchive(entries: entries)
    }

    /// Removes temporary files iOS copies into `Documents/Inbox/` after importing.
    private static func cleanupInboxCopyIfNeeded(_ url: URL) {
        let standardized = url.standardizedFileURL.path
        guard standardized.contains("/Documents/Inbox/") else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Deep Link (`qingyue://import?url=...` / `qingyue://import/bookSource?src=...`)

    private static func handleCustomScheme(
        _ url: URL,
        backupService: BackupService
    ) async -> IncomingURLOutcome {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failed("链接格式无效")
        }
        let host = (components.host ?? "").lowercased()
        guard host == "import" else {
            return .failed("未支持的指令：\(host)")
        }

        let remoteRaw = components.queryItems?.first(where: { $0.name == "url" || $0.name == "src" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let remoteRaw, let remoteURL = URL(string: remoteRaw),
              let scheme = remoteURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failed("导入链接缺少有效的 http(s) 地址")
        }

        do {
            var req = URLRequest(url: remoteURL, timeoutInterval: 20)
            req.setValue(HTTPExecutor.defaultMobileUA, forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return .failed("下载远程文件失败（HTTP \(http.statusCode)）")
            }
            let report = try backupService.importSmartData(data)
            return .importedBackup(report)
        } catch {
            return .failed("下载并导入失败：\(error.localizedDescription)")
        }
    }
}
