import BookFormatKit
import CryptoKit
import Foundation

/// Thin App-side bridge between `BookFormatKit` (format parsing) and QingYue's sandbox + SQLite storage.
enum LocalBookImporter {

    /// Imports a local `.txt`, `.epub`, or `.pdf` file into SQLite and persists local covers/PDF files.
    static func importFile(
        at fileURL: URL,
        bookRepo: BookRepository,
        options: BookFormatParseOptions = .default
    ) throws -> BookRecord {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: fileURL)
        return try importData(data, filename: fileURL.lastPathComponent, bookRepo: bookRepo, options: options)
    }

    static func importData(
        _ data: Data,
        filename: String,
        bookRepo: BookRepository,
        options: BookFormatParseOptions = .default
    ) throws -> BookRecord {
        let parsed = try BookFormatRegistry.shared.parse(data: data, filename: filename, options: options)
        let digest = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let now = Date().timeIntervalSince1970

        var coverURLString: String?
        if let coverData = parsed.coverData, !coverData.isEmpty {
            let coverPrefix = parsed.renderMode == .fixedPage ? "\(parsed.format.rawValue)_\(digest)" : digest
            coverURLString = saveLocalCover(
                data: coverData,
                bookId: coverPrefix,
                fileExtension: parsed.coverExtension ?? "jpg"
            )
        }

        switch parsed.renderMode {
        case .fixedPage:
            let bookId = "local:\(parsed.format.rawValue):\(digest)"
            let filename = "\(digest).\(parsed.format.rawValue)"
            let subfolder = parsed.format == .cbz ? "LocalCBZs" : "LocalPDFs"
            try saveLocalFixedFile(data: data, subfolder: subfolder, filename: filename, format: parsed.format)

            let pageCount = parsed.pageCount ?? 0
            let existing = try? bookRepo.fetchBook(id: bookId)
            let book = BookRecord(
                id: bookId,
                sourceId: "local",
                bookUrl: "local://\(parsed.format.rawValue)/\(filename)",
                tocUrl: nil,
                title: parsed.title,
                author: parsed.author,
                coverUrl: coverURLString ?? existing?.coverUrl,
                intro: parsed.intro,
                inBookshelf: true,
                isPinned: existing?.isPinned ?? false,
                totalChapters: pageCount,
                latestChapterTitle: "共 \(pageCount) 页",
                lastReadAt: now,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
                deletedAt: nil,
                latestChapterAt: now
            )
            try bookRepo.saveBook(book)
            return book

        case .reflowable:
            let chapters = parsed.chapters.map { (title: $0.title, body: $0.plainText) }
            guard !chapters.isEmpty else {
                throw BookFormatError.emptyContent
            }

            let bookId = "local:\(digest)"
            let existing = try? bookRepo.fetchBook(id: bookId)
            let book = BookRecord(
                id: bookId,
                sourceId: "local",
                bookUrl: "local://\(parsed.format.rawValue)/\(digest)",
                tocUrl: nil,
                title: parsed.title,
                author: parsed.author,
                coverUrl: coverURLString ?? existing?.coverUrl,
                intro: parsed.intro,
                inBookshelf: true,
                isPinned: existing?.isPinned ?? false,
                totalChapters: chapters.count,
                latestChapterTitle: chapters.last?.title,
                lastReadAt: now,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
                deletedAt: nil,
                latestChapterAt: now
            )
            return try bookRepo.importLocalBook(book: book, chapters: chapters)
        }
    }

    /// Removes sandbox PDF/CBZ and local cover files when deleting a local book from the bookshelf.
    static func deleteLocalAssets(for book: BookRecord) {
        let fm = FileManager.default
        if let pdfURL = book.localPDFFileURL {
            try? fm.removeItem(at: pdfURL)
        }
        if let cbzURL = book.localCBZFileURL {
            try? fm.removeItem(at: cbzURL)
        }
        if let cover = book.coverUrl, cover.hasPrefix("file://"), let coverURL = URL(string: cover) {
            try? fm.removeItem(at: coverURL)
        }
    }

    // MARK: - Sandbox Storage Helpers

    private static func saveLocalCover(data: Data, bookId: String, fileExtension: String) -> String? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("NovelReader/LocalCovers", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("\(bookId).\(fileExtension)")
        do {
            try data.write(to: target, options: .atomic)
            return target.absoluteString
        } catch {
            return nil
        }
    }

    private static func saveLocalFixedFile(data: Data, subfolder: String, filename: String, format: BookFormatKind) throws {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw BookFormatError.invalidDocument(format: format, reason: "无法访问应用本地存储目录")
        }
        let dir = appSupport.appendingPathComponent("NovelReader/\(subfolder)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        try data.write(to: target, options: .atomic)
    }
}
