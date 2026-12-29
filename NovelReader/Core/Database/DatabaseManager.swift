import Foundation
import GRDB

final class DatabaseManager: @unchecked Sendable {
    let writer: any DatabaseWriter

    init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    static func makeDefault() throws -> DatabaseManager {
        let fm = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dbDir = appSupport.appendingPathComponent("NovelReader", isDirectory: true)
        try fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let dbUrl = dbDir.appendingPathComponent("novel_reader.sqlite")

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA busy_timeout = 5000")
        }
        let pool = try DatabasePool(path: dbUrl.path, configuration: config)
        return try DatabaseManager(writer: pool)
    }

    static func makeInMemory() throws -> DatabaseManager {
        var config = Configuration()
        config.foreignKeysEnabled = true
        let queue = try DatabaseQueue(configuration: config)
        return try DatabaseManager(writer: queue)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            // 1. book_sources
            try db.create(table: "book_sources") { t in
                t.primaryKey("id", .text).notNull()
                t.column("source_url", .text).notNull().unique()
                t.column("name", .text).notNull()
                t.column("group_name", .text)
                t.column("source_format", .text).notNull().defaults(to: "legado")
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("weight", .integer).notNull().defaults(to: 0)
                t.column("custom_order", .integer).notNull().defaults(to: 0)
                t.column("prefer_webview", .boolean).notNull().defaults(to: false)
                t.column("min_request_interval_ms", .integer).notNull().defaults(to: 1500)
                t.column("default_t2s", .boolean).notNull().defaults(to: false)
                t.column("chapter_url_regex", .text)
                t.column("raw_json", .text).notNull()
                t.column("updated_at", .double).notNull()
                t.column("deleted_at", .double)
            }

            // 2. books
            try db.create(table: "books") { t in
                t.primaryKey("id", .text).notNull()
                t.column("source_id", .text).notNull()
                t.column("book_url", .text).notNull()
                t.column("toc_url", .text)
                t.column("title", .text).notNull()
                t.column("author", .text)
                t.column("cover_url", .text)
                t.column("intro", .text)
                t.column("in_bookshelf", .boolean).notNull().defaults(to: true)
                t.column("is_pinned", .boolean).notNull().defaults(to: false)
                t.column("total_chapters", .integer).notNull().defaults(to: 0)
                t.column("latest_chapter_title", .text)
                t.column("last_read_at", .double).notNull()
                t.column("created_at", .double).notNull()
                t.column("updated_at", .double).notNull()
                t.column("deleted_at", .double)
            }
            try db.create(index: "idx_books_shelf_read", on: "books", columns: ["in_bookshelf", "is_pinned", "last_read_at"])
            try db.create(index: "idx_books_source_url", on: "books", columns: ["source_id", "book_url"])

            // 3. chapters (metadata only, separated from chapter_bodies)
            try db.create(table: "chapters") { t in
                t.primaryKey("id", .text).notNull()
                t.column("book_id", .text).notNull().references("books", onDelete: .cascade)
                t.column("order_index", .integer).notNull()
                t.column("title", .text).notNull()
                t.column("url", .text).notNull()
                t.column("prev_url", .text)
                t.column("next_url", .text)
                t.column("is_cached", .boolean).notNull().defaults(to: false)
                t.column("word_count", .integer).notNull().defaults(to: 0)
                t.column("fetched_at", .double)
            }
            try db.create(index: "idx_chapters_book_order", on: "chapters", columns: ["book_id", "order_index"])
            try db.create(index: "idx_chapters_book_url", on: "chapters", columns: ["book_id", "url"], unique: true)

            // 4. chapter_bodies (lazy loaded + LZFSE compressed)
            try db.create(table: "chapter_bodies") { t in
                t.primaryKey("chapter_id", .text).notNull().references("chapters", onDelete: .cascade)
                t.column("content_blob", .blob).notNull()
                t.column("content_hash", .text).notNull()
                t.column("byte_size", .integer).notNull()
                t.column("last_accessed_at", .double).notNull()
            }

            // 5. reading_progress (char_offset anchored)
            try db.create(table: "reading_progress") { t in
                t.primaryKey("book_id", .text).notNull().references("books", onDelete: .cascade)
                t.column("chapter_id", .text).notNull()
                t.column("chapter_url", .text).notNull()
                t.column("chapter_title", .text).notNull()
                t.column("char_offset", .integer).notNull().defaults(to: 0)
                t.column("chapter_percent", .double).notNull().defaults(to: 0)
                t.column("updated_at", .double).notNull()
            }

            // 6. replace_rules (Legado-compatible text cleanup rules)
            try db.create(table: "replace_rules") { t in
                t.primaryKey("id", .text).notNull()
                t.column("name", .text).notNull()
                t.column("pattern", .text).notNull()
                t.column("replacement", .text).notNull().defaults(to: "")
                t.column("is_regex", .boolean).notNull().defaults(to: true)
                t.column("scope", .text)
                t.column("enabled", .boolean).notNull().defaults(to: true)
                t.column("order_index", .integer).notNull().defaults(to: 0)
            }
        }

        migrator.registerMigration("v2_book_latest_chapter_at") { db in
            try db.alter(table: "books") { t in
                t.add(column: "latest_chapter_at", .double)
            }
            // Backfill existing books with their last known row-touch time so the shelf has something to show.
            try db.execute(sql: "UPDATE books SET latest_chapter_at = updated_at WHERE latest_chapter_at IS NULL")
        }

        migrator.registerMigration("v3_source_test_results") { db in
            try db.alter(table: "book_sources") { t in
                t.add(column: "last_test_status", .text)
                t.add(column: "last_test_ms", .integer)
                t.add(column: "last_test_error", .text)
                t.add(column: "last_tested_at", .double)
            }
        }

        return migrator
    }
}
