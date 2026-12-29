import Foundation

struct QingYueBackupPayload: Codable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var app: String = "QingYue"
    var exportedAt: Double
    var books: [BookRecord]
    var progresses: [ReadingProgressRecord]
    var sources: [BookSourceRecord]
    var replaceRules: [ReplaceRuleRecord]
    var typography: TypographyConfig
    var testKeyword: String?
}

struct BackupImportReport: Equatable, Sendable {
    let formatLabel: String
    let booksImported: Int
    let progressesImported: Int
    let sourcesImported: Int
    let replaceRulesImported: Int
    let settingsRestored: Bool

    var summaryText: String {
        var parts: [String] = []
        if booksImported > 0 { parts.append("书籍 \(booksImported) 本") }
        if progressesImported > 0 { parts.append("阅读进度 \(progressesImported) 条") }
        if sourcesImported > 0 { parts.append("书源 \(sourcesImported) 个") }
        if replaceRulesImported > 0 { parts.append("净化规则 \(replaceRulesImported) 条") }
        if settingsRestored { parts.append("排版设置") }
        if parts.isEmpty {
            return "\(formatLabel)：未包含可恢复的数据"
        }
        return "\(formatLabel)：已恢复 \(parts.joined(separator: "、"))"
    }
}

final class BackupService: @unchecked Sendable {
    private static let testKeywordKey = "novel_reader.source_test_keyword"

    private let bookRepo: BookRepository
    private let sourceRepo: SourceRepository

    init(bookRepo: BookRepository, sourceRepo: SourceRepository) {
        self.bookRepo = bookRepo
        self.sourceRepo = sourceRepo
    }

    func exportFullBackupData() throws -> Data {
        let shelfItems = try bookRepo.fetchBookshelf()
        let books = shelfItems.map(\.book).filter { $0.sourceId != "builtin" }
        let bookIds = Set(books.map(\.id))
        let progresses = try bookRepo.fetchAllProgresses().filter { bookIds.contains($0.bookId) }
        let sources = try sourceRepo.fetchAllSources()
        let replaceRules = try sourceRepo.fetchReplaceRules(enabledOnly: false)
        let typography = TypographyConfig.load()
        let keyword = UserDefaults.standard.string(forKey: Self.testKeywordKey)

        let payload = QingYueBackupPayload(
            schemaVersion: QingYueBackupPayload.currentSchemaVersion,
            app: "QingYue",
            exportedAt: Date().timeIntervalSince1970,
            books: books,
            progresses: progresses,
            sources: sources,
            replaceRules: replaceRules,
            typography: typography,
            testKeyword: keyword
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(payload)
    }

    func makeDefaultBackupFilename() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        return "QingYue-backup-\(df.string(from: Date())).json"
    }

    /// Auto-detects and imports:
    /// 1. QingYue full backup JSON (`QingYueBackupPayload`)
    /// 2. Android Legado `bookshelf.json`
    /// 3. Android Legado `bookSource.json`
    /// 4. Android Legado `replaceRule.json`
    func importSmartData(_ rawInput: Data) throws -> BackupImportReport {
        var data = rawInput
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            data = data.subdata(in: 3..<data.count)
        }

        let jsonObj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])

        // 1. QingYue Full Backup Payload
        if let dict = jsonObj as? [String: Any],
           (dict["app"] as? String) == "QingYue"
            || (dict["schemaVersion"] != nil && (dict["books"] != nil || dict["sources"] != nil)) {
            let payload = try JSONDecoder().decode(QingYueBackupPayload.self, from: data)
            return try restoreQingYuePayload(payload)
        }

        // Normalize single object or array for Legado formats
        let items: [[String: Any]]
        if let arr = jsonObj as? [[String: Any]] {
            items = arr
        } else if let arrAny = jsonObj as? [Any] {
            items = arrAny.compactMap { $0 as? [String: Any] }
        } else if let dict = jsonObj as? [String: Any] {
            items = [dict]
        } else {
            throw NSError(domain: "QingYueBackup", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法识别的 JSON 备份文件格式"])
        }

        guard let sample = items.first else {
            throw NSError(domain: "QingYueBackup", code: 2, userInfo: [NSLocalizedDescriptionKey: "备份文件为空"])
        }

        // 2. Legado Book Sources (`bookSource.json`)
        if sample["bookSourceUrl"] != nil && sample["bookSourceName"] != nil {
            let report = try sourceRepo.importLegadoData(data, skipUnsupported: false)
            return BackupImportReport(
                formatLabel: "Legado 书源",
                booksImported: 0,
                progressesImported: 0,
                sourcesImported: report.imported,
                replaceRulesImported: 0,
                settingsRestored: false
            )
        }

        // 3. Legado Replace Rules (`replaceRule.json`)
        if sample["pattern"] != nil && sample["bookUrl"] == nil {
            let count = try sourceRepo.importLegadoReplaceRulesData(data)
            return BackupImportReport(
                formatLabel: "Legado 净化规则",
                booksImported: 0,
                progressesImported: 0,
                sourcesImported: 0,
                replaceRulesImported: count,
                settingsRestored: false
            )
        }

        // 4. Legado Bookshelf (`bookshelf.json`)
        if sample["bookUrl"] != nil && sample["name"] != nil {
            return try importLegadoBookshelf(items)
        }

        throw NSError(
            domain: "QingYueBackup",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "未识别为轻阅全量备份，或 Legado 书架 / 书源 / 净化规则 JSON"]
        )
    }

    // MARK: - Restore Implementations

    private func restoreQingYuePayload(_ payload: QingYueBackupPayload) throws -> BackupImportReport {
        try bookRepo.restoreBooksAndProgresses(books: payload.books, progresses: payload.progresses)

        for source in payload.sources {
            try sourceRepo.upsertSource(source)
        }
        for rule in payload.replaceRules {
            try sourceRepo.upsertReplaceRule(rule)
        }

        payload.typography.save()
        if let kw = payload.testKeyword?.trimmingCharacters(in: .whitespacesAndNewlines), !kw.isEmpty {
            UserDefaults.standard.set(kw, forKey: Self.testKeywordKey)
        }

        return BackupImportReport(
            formatLabel: "轻阅完整备份",
            booksImported: payload.books.count,
            progressesImported: payload.progresses.count,
            sourcesImported: payload.sources.count,
            replaceRulesImported: payload.replaceRules.count,
            settingsRestored: true
        )
    }

    private func importLegadoBookshelf(_ items: [[String: Any]]) throws -> BackupImportReport {
        let now = Date().timeIntervalSince1970
        var books: [BookRecord] = []
        var progresses: [ReadingProgressRecord] = []

        func str(_ v: Any?) -> String? {
            if let s = v as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }

        func intVal(_ v: Any?) -> Int? {
            if let i = v as? Int { return i }
            if let n = v as? NSNumber { return n.intValue }
            if let s = v as? String { return Int(s) }
            return nil
        }

        func timestampSeconds(_ v: Any?) -> Double? {
            let raw: Double?
            if let d = v as? Double { raw = d }
            else if let n = v as? NSNumber { raw = n.doubleValue }
            else if let s = v as? String { raw = Double(s) }
            else { raw = nil }
            guard let raw, raw > 0 else { return nil }
            return raw > 10_000_000_000 ? raw / 1000.0 : raw
        }

        for item in items {
            guard let bookUrl = str(item["bookUrl"]),
                  let name = str(item["name"]) else {
                continue
            }

            let rawOrigin = str(item["origin"]) ?? ""
            let isLocal = rawOrigin.isEmpty || rawOrigin == "loc_book" || !bookUrl.lowercased().hasPrefix("http")
            // Skip Android local file paths that cannot be read on iOS
            if isLocal { continue }

            let sourceId = BookSourceRecord.normalizedId(for: rawOrigin)
            let tocUrl = str(item["tocUrl"])
            let author = str(item["author"])
            let coverUrl = str(item["customCoverUrl"]) ?? str(item["coverUrl"])
            let intro = str(item["customIntro"]) ?? str(item["intro"])
            let latestTitle = str(item["latestChapterTitle"])
            let totalChapters = intVal(item["totalChapterNum"]) ?? 0
            let lastReadAt = timestampSeconds(item["durChapterTime"]) ?? now
            let latestAt = timestampSeconds(item["latestChapterTime"])

            // Reuse existing book ID if already on shelf, otherwise deterministic UUID
            let existing = try? bookRepo.findBook(sourceId: sourceId, bookUrl: bookUrl)
            let bookId = existing?.id ?? UUID().uuidString

            let record = BookRecord(
                id: bookId,
                sourceId: sourceId,
                bookUrl: bookUrl,
                tocUrl: tocUrl,
                title: name,
                author: author,
                coverUrl: coverUrl,
                intro: intro,
                inBookshelf: true,
                isPinned: existing?.isPinned ?? false,
                totalChapters: max(existing?.totalChapters ?? 0, totalChapters),
                latestChapterTitle: latestTitle ?? existing?.latestChapterTitle,
                lastReadAt: lastReadAt,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
                deletedAt: nil,
                latestChapterAt: latestAt ?? existing?.latestChapterAt
            )
            books.append(record)

            if let durTitle = str(item["durChapterTitle"]) {
                let durPos = max(0, intVal(item["durChapterPos"]) ?? 0)
                let progress = ReadingProgressRecord(
                    bookId: bookId,
                    chapterId: existing.flatMap { try? bookRepo.fetchProgress(bookId: $0.id)?.chapterId } ?? "",
                    chapterUrl: existing.flatMap { try? bookRepo.fetchProgress(bookId: $0.id)?.chapterUrl } ?? "",
                    chapterTitle: durTitle,
                    charOffset: durPos,
                    chapterPercent: 0,
                    updatedAt: lastReadAt
                )
                progresses.append(progress)
            }
        }

        guard !books.isEmpty else {
            throw NSError(domain: "QingYueBackup", code: 4, userInfo: [NSLocalizedDescriptionKey: "未找到可导入的在线书籍条目（Android 本地文件路径不支持跨设备迁移）"])
        }

        try bookRepo.restoreBooksAndProgresses(books: books, progresses: progresses)

        return BackupImportReport(
            formatLabel: "Legado 书架",
            booksImported: books.count,
            progressesImported: progresses.count,
            sourcesImported: 0,
            replaceRulesImported: 0,
            settingsRestored: false
        )
    }
}
