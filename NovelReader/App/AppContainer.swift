import Foundation
import Observation

struct ReaderLaunchTarget: Identifiable, Hashable {
    let id = UUID()
    let book: BookRecord
    let initialChapterId: String?
}

@MainActor
@Observable
final class AppContainer {
    let database: DatabaseManager
    let bookRepo: BookRepository
    let sourceRepo: SourceRepository
    let contentService: SourceContentService
    let preloadScheduler: PreloadScheduler
    let backupService: BackupService
    let webDAVClient: WebDAVClient

    var activeReaderTarget: ReaderLaunchTarget?
    var bookshelfRefreshToken = UUID()
    var cachedSearchVariants: [String: [SearchBookResult]] = [:]

    init() {
        NovelReaderLegadoBridge.install()
        do {
            let db = try DatabaseManager.makeDefault()
            self.database = db
            self.bookRepo = BookRepository(database: db)
            self.sourceRepo = SourceRepository(database: db)
            self.contentService = SourceContentService(sourceRepo: sourceRepo, bookRepo: bookRepo)
            self.preloadScheduler = PreloadScheduler(contentService: contentService, bookRepo: bookRepo)
            self.backupService = BackupService(bookRepo: bookRepo, sourceRepo: sourceRepo)
            self.webDAVClient = WebDAVClient()

            try sourceRepo.seedDefaultsIfNeeded()
            try bookRepo.seedSampleBookIfNeeded()
        } catch {
            fatalError("Failed to initialize NovelReader database: \(error)")
        }
    }

    func notifyBookshelfChanged() {
        bookshelfRefreshToken = UUID()
    }

    func openReader(book: BookRecord, chapterId: String? = nil, candidateSources: [SearchBookResult]? = nil) {
        if let candidateSources, !candidateSources.isEmpty {
            cachedSearchVariants[book.id] = candidateSources
        }
        activeReaderTarget = ReaderLaunchTarget(book: book, initialChapterId: chapterId)
    }

    func closeReader() {
        activeReaderTarget = nil
        bookshelfRefreshToken = UUID()
    }
}
