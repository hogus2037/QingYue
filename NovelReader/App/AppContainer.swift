import Foundation
import Observation

struct ReaderLaunchTarget: Identifiable, Hashable {
    let id = UUID()
    let book: BookRecord
    let initialChapterId: String?
}

struct IncomingBannerMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isError: Bool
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
    var sourcesRefreshToken = UUID()
    var incomingBanner: IncomingBannerMessage?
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

    func notifySourcesChanged() {
        sourcesRefreshToken = UUID()
    }

    func handleIncomingURL(_ url: URL) async {
        let bookRepo = self.bookRepo
        let backupService = self.backupService
        let outcome = await Task.detached(priority: .userInitiated) {
            await IncomingURLHandler.handle(url: url, bookRepo: bookRepo, backupService: backupService)
        }.value
        applyIncomingOutcome(outcome)
    }

    /// Picks up any files staged by `QingYueShareExtension` if the user switched back to QingYue manually.
    func drainPendingShareExtensionInbox() async {
        let bookRepo = self.bookRepo
        let backupService = self.backupService
        let outcomes = await Task.detached(priority: .userInitiated) {
            IncomingURLHandler.drainPendingSharedInbox(bookRepo: bookRepo, backupService: backupService)
        }.value
        guard !outcomes.isEmpty else { return }
        if let bookOutcome = outcomes.first(where: { if case .importedBook = $0 { return true }; return false }) {
            applyIncomingOutcome(bookOutcome)
        } else if let first = outcomes.first {
            applyIncomingOutcome(first)
        }
    }

    private func applyIncomingOutcome(_ outcome: IncomingURLOutcome) {
        switch outcome {
        case .importedBook(let book):
            notifyBookshelfChanged()
            let unit = book.isFixedPageLocalBook ? "页" : "章"
            showIncomingBanner("已导入《\(book.title)》（共 \(book.totalChapters) \(unit)）", isError: false)
            openReader(book: book)
        case .importedBackup(let report):
            notifyBookshelfChanged()
            notifySourcesChanged()
            showIncomingBanner(report.summaryText, isError: false)
        case .failed(let message):
            showIncomingBanner(message, isError: true)
        }
    }

    func showIncomingBanner(_ text: String, isError: Bool) {
        let msg = IncomingBannerMessage(text: text, isError: isError)
        incomingBanner = msg
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.6))
            if self?.incomingBanner?.id == msg.id {
                self?.incomingBanner = nil
            }
        }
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
