import Foundation
import GRDB

struct ReplaceRuleRecord: Identifiable, Hashable, Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "replace_rules"

    var id: String
    var name: String
    var pattern: String
    var replacement: String
    var isRegex: Bool
    var scope: String?
    var enabled: Bool
    var orderIndex: Int

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case pattern
        case replacement
        case isRegex = "is_regex"
        case scope
        case enabled
        case orderIndex = "order_index"
    }
}
