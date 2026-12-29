import Foundation
import GRDB

final class SourceRepository: @unchecked Sendable {
    private let writer: any DatabaseWriter

    init(database: DatabaseManager) {
        self.writer = database.writer
    }

    // MARK: - Book Sources

    func fetchAllSources() throws -> [BookSourceRecord] {
        try writer.read { db in
            try BookSourceRecord
                .filter(Column("deleted_at") == nil)
                .order(Column("custom_order").asc, Column("weight").desc, Column("name").asc)
                .fetchAll(db)
        }
    }

    func fetchEnabledSources() throws -> [BookSourceRecord] {
        try writer.read { db in
            try BookSourceRecord
                .filter(Column("deleted_at") == nil && Column("enabled") == true)
                .order(Column("custom_order").asc, Column("weight").desc, Column("name").asc)
                .fetchAll(db)
        }
    }

    func fetchSource(id: String) throws -> BookSourceRecord? {
        try writer.read { db in
            try BookSourceRecord.fetchOne(db, key: id)
        }
    }

    func matchingSource(for url: URL) throws -> BookSourceRecord? {
        guard let host = url.host?.lowercased() else { return nil }
        let sources = try fetchEnabledSources()
        return sources.first { source in
            if let srcHost = URL(string: source.sourceUrl)?.host?.lowercased(),
               host == srcHost || host.hasSuffix("." + srcHost) {
                return true
            }
            return false
        }
    }

    func upsertSource(_ source: BookSourceRecord) throws {
        try writer.write { db in
            try source.save(db)
        }
    }

    /// Atomically updates an existing source (deleting oldId if its normalized URL id changed) or inserts a new one.
    func saveEditedSource(_ source: BookSourceRecord, replacingOldId oldId: String?) throws {
        try writer.write { db in
            if let oldId, oldId != source.id {
                _ = try BookSourceRecord.deleteOne(db, key: oldId)
            }
            try source.save(db)
        }
    }

    struct ImportReport: Sendable {
        let imported: Int
        let skipped: Int
        let skippedUnsupported: Int
        let compatibleCount: Int
        let partialCount: Int
        let unsupportedCount: Int

        init(
            imported: Int,
            skipped: Int,
            skippedUnsupported: Int = 0,
            compatibleCount: Int = 0,
            partialCount: Int = 0,
            unsupportedCount: Int = 0
        ) {
            self.imported = imported
            self.skipped = skipped
            self.skippedUnsupported = skippedUnsupported
            self.compatibleCount = compatibleCount
            self.partialCount = partialCount
            self.unsupportedCount = unsupportedCount
        }
    }

    func importLegadoJSON(_ jsonString: String, skipUnsupported: Bool = false) throws -> Int {
        let cleaned = jsonString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        guard let data = cleaned.data(using: .utf8) else {
            throw NSError(domain: "SourceImport", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效的 UTF-8 文本"])
        }
        return try importLegadoData(data, skipUnsupported: skipUnsupported).imported
    }

    func importLegadoData(_ data: Data, skipUnsupported: Bool = false) throws -> ImportReport {
        // Strip UTF-8 BOM if present
        var rawData = data
        if rawData.count >= 3 && rawData[0] == 0xEF && rawData[1] == 0xBB && rawData[2] == 0xBF {
            rawData = rawData.subdata(in: 3..<rawData.count)
        }

        let jsonObj = try JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed])
        let rawItems: [[String: Any]]
        if let arr = jsonObj as? [[String: Any]] {
            rawItems = arr
        } else if let arrAny = jsonObj as? [Any] {
            rawItems = arrAny.compactMap { $0 as? [String: Any] }
        } else if let dict = jsonObj as? [String: Any] {
            rawItems = [dict]
        } else {
            throw NSError(domain: "SourceImport", code: 2, userInfo: [NSLocalizedDescriptionKey: "JSON 顶层必须是书源对象或书源数组"])
        }

        guard !rawItems.isEmpty else {
            throw NSError(domain: "SourceImport", code: 3, userInfo: [NSLocalizedDescriptionKey: "未解析到任何有效书源条目"])
        }

        let now = Date().timeIntervalSince1970
        let decoder = JSONDecoder()
        var records: [BookSourceRecord] = []
        records.reserveCapacity(rawItems.count)
        var skipped = 0
        var skippedUnsupported = 0
        var compatibleCount = 0
        var partialCount = 0
        var unsupportedCount = 0

        func stringVal(_ v: Any?) -> String? {
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }
        func intVal(_ v: Any?) -> Int? {
            if let i = v as? Int { return i }
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String { return Int(s) }
            return nil
        }
        func boolVal(_ v: Any?) -> Bool? {
            if let b = v as? Bool { return b }
            if let n = v as? NSNumber { return n.intValue != 0 }
            if let s = v as? String { return (s as NSString).boolValue }
            return nil
        }

        for dict in rawItems {
            guard let rawName = stringVal(dict["bookSourceName"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let rawUrl = stringVal(dict["bookSourceUrl"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty, !rawUrl.isEmpty else {
                skipped += 1
                continue
            }

            let sourceType = intVal(dict["bookSourceType"]) ?? 0
            if sourceType != 0 {
                skipped += 1
                continue
            }

            guard let itemData = try? JSONSerialization.data(withJSONObject: dict, options: []),
                  let rawJson = String(data: itemData, encoding: .utf8) else {
                skipped += 1
                continue
            }

            if let legado = try? decoder.decode(LegadoBookSource.self, from: itemData) {
                let compat = BookSourceCompatibilityChecker.check(legado)
                if skipUnsupported && compat.level == .unsupported {
                    skippedUnsupported += 1
                    continue
                }
                switch compat.level {
                case .compatible: compatibleCount += 1
                case .partial: partialCount += 1
                case .unsupported: unsupportedCount += 1
                }
            }

            let searchUrl = stringVal(dict["searchUrl"]) ?? ""
            let contentRule = (dict["ruleContent"] as? [String: Any])?["content"] as? String ?? ""
            let preferWebView = searchUrl.contains("\"webView\"") || contentRule.contains("webView")
            let id = BookSourceRecord.normalizedId(for: rawUrl)

            let record = BookSourceRecord(
                id: id,
                sourceUrl: rawUrl,
                name: rawName,
                groupName: stringVal(dict["bookSourceGroup"]),
                sourceFormat: SourceFormat.legado.rawValue,
                enabled: boolVal(dict["enabled"]) ?? true,
                weight: intVal(dict["weight"]) ?? 0,
                customOrder: intVal(dict["customOrder"]) ?? 0,
                preferWebView: preferWebView,
                minRequestIntervalMs: 1500,
                defaultT2S: false,
                chapterUrlRegex: nil,
                rawJson: rawJson,
                updatedAt: now,
                deletedAt: nil
            )
            records.append(record)
        }

        guard !records.isEmpty else {
            let totalSkipped = skipped + skippedUnsupported
            throw NSError(domain: "SourceImport", code: 4, userInfo: [NSLocalizedDescriptionKey: "没有可导入的文字小说书源（已跳过 \(totalSkipped) 条）"])
        }

        try writer.write { db in
            for record in records {
                try record.save(db)
            }
        }
        return ImportReport(
            imported: records.count,
            skipped: skipped,
            skippedUnsupported: skippedUnsupported,
            compatibleCount: compatibleCount,
            partialCount: partialCount,
            unsupportedCount: unsupportedCount
        )
    }

    func setEnabled(id: String, enabled: Bool) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE book_sources SET enabled = ?, updated_at = ? WHERE id = ?",
                arguments: [enabled, Date().timeIntervalSince1970, id]
            )
        }
    }

    func setEnabled(ids: [String], enabled: Bool) throws {
        guard !ids.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        try writer.write { db in
            for id in ids {
                try db.execute(
                    sql: "UPDATE book_sources SET enabled = ?, updated_at = ? WHERE id = ?",
                    arguments: [enabled, now, id]
                )
            }
        }
    }

    func setPreferWebView(id: String, prefer: Bool) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE book_sources SET prefer_webview = ?, updated_at = ? WHERE id = ?",
                arguments: [prefer, Date().timeIntervalSince1970, id]
            )
        }
    }

    struct SourceTestOutcomeUpdate: Sendable {
        let id: String
        let status: SourcePersistedTestStatus?
        let latencyMs: Int?
        let error: String?
        let testedAt: Double?
    }

    func updateTestResult(_ update: SourceTestOutcomeUpdate) throws {
        try updateTestResults([update])
    }

    func updateTestResults(_ updates: [SourceTestOutcomeUpdate]) throws {
        guard !updates.isEmpty else { return }
        try writer.write { db in
            for u in updates {
                try db.execute(
                    sql: """
                    UPDATE book_sources
                    SET last_test_status = ?, last_test_ms = ?, last_test_error = ?, last_tested_at = ?
                    WHERE id = ?
                    """,
                    arguments: [u.status?.rawValue, u.latencyMs, u.error, u.testedAt, u.id]
                )
            }
        }
    }

    func deleteSource(id: String) throws {
        try writer.write { db in
            _ = try BookSourceRecord.deleteOne(db, key: id)
        }
    }

    func deleteSources(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try writer.write { db in
            _ = try BookSourceRecord.deleteAll(db, keys: ids)
        }
    }

    // MARK: - Replace Rules

    func fetchReplaceRules(enabledOnly: Bool = false) throws -> [ReplaceRuleRecord] {
        try writer.read { db in
            var query = ReplaceRuleRecord.all()
            if enabledOnly {
                query = query.filter(Column("enabled") == true)
            }
            return try query.order(Column("order_index").asc).fetchAll(db)
        }
    }

    func upsertReplaceRule(_ rule: ReplaceRuleRecord) throws {
        try writer.write { db in
            try rule.save(db)
        }
    }

    func deleteReplaceRule(id: String) throws {
        try writer.write { db in
            _ = try ReplaceRuleRecord.deleteOne(db, key: id)
        }
    }

    func deleteReplaceRules(ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try writer.write { db in
            _ = try ReplaceRuleRecord.deleteAll(db, keys: ids)
        }
    }

    func setReplaceRulesEnabled(ids: [String], enabled: Bool) throws {
        guard !ids.isEmpty else { return }
        try writer.write { db in
            for id in ids {
                try db.execute(
                    sql: "UPDATE replace_rules SET enabled = ? WHERE id = ?",
                    arguments: [enabled, id]
                )
            }
        }
    }

    func updateReplaceRulesOrder(_ ordered: [ReplaceRuleRecord]) throws {
        try writer.write { db in
            for (idx, item) in ordered.enumerated() {
                try db.execute(
                    sql: "UPDATE replace_rules SET order_index = ? WHERE id = ?",
                    arguments: [idx, item.id]
                )
            }
        }
    }

    /// Imports Legado-compatible replace rules JSON (single object or array).
    func importLegadoReplaceRulesData(_ data: Data) throws -> Int {
        var rawData = data
        if rawData.count >= 3 && rawData[0] == 0xEF && rawData[1] == 0xBB && rawData[2] == 0xBF {
            rawData = rawData.subdata(in: 3..<rawData.count)
        }

        let jsonObj = try JSONSerialization.jsonObject(with: rawData, options: [.fragmentsAllowed])
        let items: [[String: Any]]
        if let arr = jsonObj as? [[String: Any]] {
            items = arr
        } else if let arrAny = jsonObj as? [Any] {
            items = arrAny.compactMap { $0 as? [String: Any] }
        } else if let dict = jsonObj as? [String: Any] {
            items = [dict]
        } else {
            throw NSError(domain: "ReplaceRuleImport", code: 1, userInfo: [NSLocalizedDescriptionKey: "JSON 顶层必须是替换规则对象或数组"])
        }

        func str(_ v: Any?) -> String? {
            if let s = v as? String { return s }
            if let n = v as? NSNumber { return n.stringValue }
            return nil
        }
        func boolVal(_ v: Any?) -> Bool? {
            if let b = v as? Bool { return b }
            if let n = v as? NSNumber { return n.intValue != 0 }
            if let s = v as? String { return (s as NSString).boolValue }
            return nil
        }

        let existing = try fetchReplaceRules(enabledOnly: false)
        var nextOrder = (existing.map(\.orderIndex).max() ?? -1) + 1
        var records: [ReplaceRuleRecord] = []

        for dict in items {
            guard let pattern = str(dict["pattern"]), !pattern.isEmpty else { continue }
            let name = str(dict["name"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = str(dict["replacement"]) ?? ""
            let isRegex = boolVal(dict["isRegex"]) ?? true
            let enabled = boolVal(dict["isEnabled"]) ?? boolVal(dict["enabled"]) ?? true
            let scope = str(dict["scope"])?.trimmingCharacters(in: .whitespacesAndNewlines)

            // Match existing rule with same pattern + scope to avoid duplicates
            let matchedId = existing.first(where: { $0.pattern == pattern && ($0.scope ?? "") == (scope ?? "") })?.id
            let record = ReplaceRuleRecord(
                id: matchedId ?? UUID().uuidString,
                name: (name?.isEmpty == false ? name! : pattern.prefix(20).description),
                pattern: pattern,
                replacement: replacement,
                isRegex: isRegex,
                scope: (scope?.isEmpty == false) ? scope : nil,
                enabled: enabled,
                orderIndex: nextOrder
            )
            nextOrder += 1
            records.append(record)
        }

        guard !records.isEmpty else {
            throw NSError(domain: "ReplaceRuleImport", code: 2, userInfo: [NSLocalizedDescriptionKey: "未解析到有效的替换规则条目（需要 pattern 字段）"])
        }

        try writer.write { db in
            for record in records {
                try record.save(db)
            }
        }
        return records.count
    }

    // MARK: - Defaults

    func seedDefaultsIfNeeded() throws {
        // Ship strictly as a clean, neutral reader tool with generic formatting rules only — no bundled third-party book sources.
        let builtinRules: [ReplaceRuleRecord] = [
            ReplaceRuleRecord(
                id: "builtin:remove-chapter-end-ad",
                name: "去除本章未完/翻页提示",
                pattern: #"(?m)^\s*(本章未完.*|请点击下一页继续阅读.*|請點擊下一頁繼續閱讀.*|小提示：按回车.*|记住本站网址.*|記住本站網址.*|本章完\s*$)\s*$"#,
                replacement: "",
                isRegex: true,
                scope: nil,
                enabled: true,
                orderIndex: 0
            ),
            ReplaceRuleRecord(
                id: "builtin:collapse-blank-lines",
                name: "合并多余空行",
                pattern: #"\n{3,}"#,
                replacement: "\n\n",
                isRegex: true,
                scope: nil,
                enabled: true,
                orderIndex: 1
            )
        ]

        let existingRuleIds = Set(((try? fetchReplaceRules(enabledOnly: false)) ?? []).map(\.id))
        for r in builtinRules where !existingRuleIds.contains(r.id) {
            try upsertReplaceRule(r)
        }
    }
}
