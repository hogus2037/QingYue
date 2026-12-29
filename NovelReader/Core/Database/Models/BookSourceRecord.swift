import Foundation
import GRDB

enum SourceFormat: String, Codable, Sendable {
    case legado
    case browserRule = "browser_rule"
}

enum SourcePersistedTestStatus: String, Codable, Sendable {
    case ok
    case challenge
    case failed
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
    var lastTestStatus: String? = nil
    var lastTestMs: Int? = nil
    var lastTestError: String? = nil
    var lastTestedAt: Double? = nil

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
        case lastTestStatus = "last_test_status"
        case lastTestMs = "last_test_ms"
        case lastTestError = "last_test_error"
        case lastTestedAt = "last_tested_at"
    }

    var format: SourceFormat {
        SourceFormat(rawValue: sourceFormat) ?? .legado
    }

    var persistedTestStatus: SourcePersistedTestStatus? {
        lastTestStatus.flatMap(SourcePersistedTestStatus.init(rawValue:))
    }

    var groupTags: [String] {
        guard let raw = groupName, !raw.isEmpty else { return [] }
        var seen = Set<String>()
        var tags: [String] = []
        for piece in raw.components(separatedBy: CharacterSet(charactersIn: ",，;；")) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                tags.append(trimmed)
            }
        }
        return tags
    }

    var displayHost: String {
        URL(string: sourceUrl)?.host ?? sourceUrl
    }

    func decodedLegadoSource() -> LegadoBookSource? {
        guard let data = rawJson.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LegadoBookSource.self, from: data)
    }

    /// True if the source declares a non-empty `exploreUrl` and has not explicitly disabled explore.
    var hasExplore: Bool {
        guard rawJson.contains("exploreUrl"),
              let legado = decodedLegadoSource(),
              legado.enabledExplore != false,
              let explore = legado.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !explore.isEmpty else {
            return false
        }
        return true
    }

    /// Resolves a navigable HTTP(S) `loginUrl` for interactive WebView login (skips JS-only pseudo login scripts).
    var resolvedLoginURL: URL? {
        guard rawJson.contains("loginUrl"),
              let legado = decodedLegadoSource(),
              let raw = legado.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.hasPrefix("@js:"),
              !raw.contains("<js>") else {
            return nil
        }
        let resolved = LegadoRequestSpec.resolveURL(raw, baseUrl: legado.bookSourceUrl)
        guard let url = URL(string: resolved),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    static func normalizedId(for sourceUrl: String) -> String {
        var trimmed = sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}
