import Foundation
import GRDB

struct ChapterRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "chapters"

    var id: String
    var bookId: String
    var orderIndex: Int
    var title: String
    var url: String
    var prevUrl: String?
    var nextUrl: String?
    var isCached: Bool
    var wordCount: Int
    var fetchedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case bookId = "book_id"
        case orderIndex = "order_index"
        case title
        case url
        case prevUrl = "prev_url"
        case nextUrl = "next_url"
        case isCached = "is_cached"
        case wordCount = "word_count"
        case fetchedAt = "fetched_at"
    }
}

struct ChapterBodyRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "chapter_bodies"

    var chapterId: String
    var contentBlob: Data
    var contentHash: String
    var byteSize: Int
    var lastAccessedAt: Double

    var id: String { chapterId }

    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id"
        case contentBlob = "content_blob"
        case contentHash = "content_hash"
        case byteSize = "byte_size"
        case lastAccessedAt = "last_accessed_at"
    }
}
