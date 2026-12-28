import Foundation
import GRDB

enum SourceFormat: String, Codable, Sendable {
    case legado
    case browserRule = "browser_rule"
}

struct BookSourceRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "book_sources"

    var id: String
    var sourceUrl: String
    var name: String
    var groupName: String?
    var sourceFormat: String
    var enabled: Bool
    var weight: Int
    var customOrder: Int
    var preferWebView: Bool
    var minRequestIntervalMs: Int
    var defaultT2S: Bool
    var chapterUrlRegex: String?
    var rawJson: String
    var updatedAt: Double
    var deletedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case sourceUrl = "source_url"
        case name
        case groupName = "group_name"
        case sourceFormat = "source_format"
        case enabled
        case weight
        case customOrder = "custom_order"
        case preferWebView = "prefer_webview"
        case minRequestIntervalMs = "min_request_interval_ms"
        case defaultT2S = "default_t2s"
        case chapterUrlRegex = "chapter_url_regex"
        case rawJson = "raw_json"
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }

    var format: SourceFormat {
        SourceFormat(rawValue: sourceFormat) ?? .legado
    }

    func decodedLegadoSource() -> LegadoBookSource? {
        guard let data = rawJson.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LegadoBookSource.self, from: data)
    }

    static func normalizedId(for sourceUrl: String) -> String {
        var trimmed = sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}
