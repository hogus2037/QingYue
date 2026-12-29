import BookFormatKit
import Foundation
import UIKit

enum IncomingURLOutcome: Sendable {
    case importedBook(BookRecord)
    case importedBackup(BackupImportReport)
    case failed(String)
}

/// Handles files shared into QingYue via iOS "Open In / Share Sheet" (`CFBundleDocumentTypes`),
/// `QingYueShareExtension` handoff, and `qingyue://import?url=...` deep links.
enum IncomingURLHandler {
    private static let shareMetaPasteboardType = "org.qingyue.share.meta"
    private static let shareDataPasteboardType = "org.qingyue.share.data"

    private struct SharePayloadMeta: Codable {
        let token: String
        let filename: String
    }

    static func handle(
        url: URL,
        bookRepo: BookRepository,
        backupService: BackupService
    ) async -> IncomingURLOutcome {
        if url.isFileURL {
            return handleFileURL(url, bookRepo: bookRepo, backupService: backupService)
        }

        if url.scheme?.lowercased() == "qingyue" {
            return await handleCustomScheme(url, bookRepo: bookRepo, backupService: backupService)
        }

        return .failed("不支持的打开链接：\(url.absoluteString)")
    }

    /// Consumes a file staged by `QingYueShareExtension` via zero-entitlement local pasteboard handoff.
    /// Calls `UIPasteboard.general.contains(pasteboardTypes:)` first so normal app launches never touch the clipboard.
    static func drainPendingSharedInbox(
        token: String? = nil,
        bookRepo: BookRepository,
        backupService: BackupService
    ) -> [IncomingURLOutcome] {
        let pb = UIPasteboard.general
        guard pb.contains(pasteboardTypes: [shareMetaPasteboardType]),
              let metaData = pb.data(forPasteboardType: shareMetaPasteboardType),
              let meta = try? JSONDecoder().decode(SharePayloadMeta.self, from: metaData) else {
            return []
        }

        if let token, !token.isEmpty, meta.token != token {
            return []
        }

        guard let payloadData = pb.data(forPasteboardType: shareDataPasteboardType), !payloadData.isEmpty else {
            pb.items = []
            return [.failed("未能读取分享文件数据")]
        }

        // Clear temporary handoff item immediately so it is never imported twice
        pb.items = []
        return [handleRawData(payloadData, filename: meta.filename, bookRepo: bookRepo, backupService: backupService)]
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

            return handleRawData(data, filename: url.lastPathComponent, bookRepo: bookRepo, backupService: backupService)
        } catch {
            return .failed("导入「\(url.lastPathComponent)」失败：\(error.localizedDescription)")
        }
    }

    private static func handleRawData(
        _ data: Data,
        filename: String,
        bookRepo: BookRepository,
        backupService: BackupService
    ) -> IncomingURLOutcome {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        do {
            if ext == "json" {
                let report = try backupService.importSmartData(data)
                return .importedBackup(report)
            }

            if ["txt", "text", "epub", "pdf", "cbz", ""].contains(ext) {
                let book = try LocalBookImporter.importData(data, filename: filename, bookRepo: bookRepo)
                return .importedBook(book)
            }

            if let trimmedFirst = data.first(where: { ![0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) }),
               trimmedFirst == UInt8(ascii: "{") || trimmedFirst == UInt8(ascii: "[") {
                if let report = try? backupService.importSmartData(data) {
                    return .importedBackup(report)
                }
            }

            return .failed("暂不支持 .\(ext) 文件，目前支持 TXT、EPUB、PDF、CBZ 和 JSON（书源/备份）")
        } catch {
            return .failed("导入「\(filename)」失败：\(error.localizedDescription)")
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

    // MARK: - Deep Link (`qingyue://inbox?token=...` / `qingyue://import?url=...`)

    private static func handleCustomScheme(
        _ url: URL,
        bookRepo: BookRepository,
        backupService: BackupService
    ) async -> IncomingURLOutcome {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .failed("链接格式无效")
        }
        let host = (components.host ?? "").lowercased()

        if host == "inbox" || host == "share-inbox" {
            let token = components.queryItems?.first(where: { $0.name == "token" })?.value
            let outcomes = drainPendingSharedInbox(token: token, bookRepo: bookRepo, backupService: backupService)
            if let bookOutcome = outcomes.first(where: { if case .importedBook = $0 { return true }; return false }) {
                return bookOutcome
            }
            if let first = outcomes.first {
                return first
            }
            return .failed("未找到待导入的共享文件")
        }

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
