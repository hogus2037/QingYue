import Foundation
import GRDB

struct ReadingProgressRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "reading_progress"

    var bookId: String
    var chapterId: String
    var chapterUrl: String
    var chapterTitle: String
    var charOffset: Int
    var chapterPercent: Double
    var updatedAt: Double

    var id: String { bookId }

    enum CodingKeys: String, CodingKey {
        case bookId = "book_id"
        case chapterId = "chapter_id"
        case chapterUrl = "chapter_url"
        case chapterTitle = "chapter_title"
        case charOffset = "char_offset"
        case chapterPercent = "chapter_percent"
        case updatedAt = "updated_at"
    }
}
