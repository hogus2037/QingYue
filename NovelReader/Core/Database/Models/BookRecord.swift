import Foundation
import GRDB

struct BookRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "books"

    var id: String
    var sourceId: String
    var bookUrl: String
    var tocUrl: String?
    var title: String
    var author: String?
    var coverUrl: String?
    var intro: String?
    var inBookshelf: Bool
    var isPinned: Bool
    var totalChapters: Int
    var latestChapterTitle: String?
    var lastReadAt: Double
    var createdAt: Double
    var updatedAt: Double
    var deletedAt: Double?
    /// Timestamp of the last time the newest chapter changed (new chapter appeared or TOC synced to a different tail).
    /// Mirrors what 起点 calls "更新时间" on the bookshelf row; `updatedAt` is a generic row-touch time and is bumped by reading too.
    var latestChapterAt: Double? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case sourceId = "source_id"
        case bookUrl = "book_url"
        case tocUrl = "toc_url"
        case title
        case author
        case coverUrl = "cover_url"
        case intro
        case inBookshelf = "in_bookshelf"
        case isPinned = "is_pinned"
        case totalChapters = "total_chapters"
        case latestChapterTitle = "latest_chapter_title"
        case lastReadAt = "last_read_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
        case latestChapterAt = "latest_chapter_at"
    }

    var isLocalPDF: Bool {
        sourceId == "local" && bookUrl.hasPrefix("local://pdf/")
    }

    var isLocalCBZ: Bool {
        sourceId == "local" && bookUrl.hasPrefix("local://cbz/")
    }

    var isFixedPageLocalBook: Bool {
        isLocalPDF || isLocalCBZ
    }

    /// Resolves the sandbox file URL for an imported local PDF (`local://pdf/<filename>`).
    var localPDFFileURL: URL? {
        guard isLocalPDF else { return nil }
        let filename = String(bookUrl.dropFirst("local://pdf/".count))
        guard !filename.isEmpty,
              let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("NovelReader/LocalPDFs", isDirectory: true)
            .appendingPathComponent(filename)
    }

    /// Resolves the sandbox file URL for an imported local CBZ (`local://cbz/<filename>`).
    var localCBZFileURL: URL? {
        guard isLocalCBZ else { return nil }
        let filename = String(bookUrl.dropFirst("local://cbz/".count))
        guard !filename.isEmpty,
              let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("NovelReader/LocalCBZs", isDirectory: true)
            .appendingPathComponent(filename)
    }
}

struct BookshelfItem: Identifiable, Hashable, Sendable {
    var book: BookRecord
    var progress: ReadingProgressRecord?
    var chapterCount: Int = 0
    var currentChapterIndex: Int? = nil
    var cachedChapters: Int
    var cacheBytes: Int64

    var id: String { book.id }

    var effectiveTotalChapters: Int {
        max(chapterCount, book.totalChapters)
    }

    /// Remaining unread chapters after the user's current chapter position.
    var unreadChapters: Int {
        let total = effectiveTotalChapters
        guard total > 0 else { return 0 }
        if let idx = currentChapterIndex {
            return max(0, total - 1 - idx)
        }
        return total
    }
}
