import Foundation
import CoreGraphics
import CoreText

struct PageSlice: Equatable, @unchecked Sendable {
    let pageIndex: Int
    let range: NSRange
    let ctFrame: CTFrame?

    init(pageIndex: Int, range: NSRange, ctFrame: CTFrame? = nil) {
        self.pageIndex = pageIndex
        self.range = range
        self.ctFrame = ctFrame
    }

    static func == (lhs: PageSlice, rhs: PageSlice) -> Bool {
        lhs.pageIndex == rhs.pageIndex && lhs.range == rhs.range
    }
}

struct ChapterLayout: Equatable {
    let id: UUID
    let chapterId: String
    let chapterTitle: String
    let attributedText: NSAttributedString
    let pages: [PageSlice]
    let contentRect: CGRect
    let viewportSize: CGSize

    init(
        id: UUID = UUID(),
        chapterId: String,
        chapterTitle: String,
        attributedText: NSAttributedString,
        pages: [PageSlice],
        contentRect: CGRect,
        viewportSize: CGSize
    ) {
        self.id = id
        self.chapterId = chapterId
        self.chapterTitle = chapterTitle
        self.attributedText = attributedText
        self.pages = pages
        self.contentRect = contentRect
        self.viewportSize = viewportSize
    }

    static func == (lhs: ChapterLayout, rhs: ChapterLayout) -> Bool {
        lhs.id == rhs.id
    }

    var pageCount: Int { pages.count }

    /// Finds the page index containing `charOffset` (UTF-16 index), preserving reading position across typography changes.
    func pageIndex(forCharOffset charOffset: Int) -> Int {
        guard !pages.isEmpty else { return 0 }
        let clamped = max(0, charOffset)

        var low = 0
        var high = pages.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let range = pages[mid].range
            if clamped < range.location {
                high = mid - 1
            } else if clamped >= NSMaxRange(range) {
                low = mid + 1
            } else {
                return mid
            }
        }
        return min(max(0, low), pages.count - 1)
    }

    func charOffset(forPageIndex pageIndex: Int) -> Int {
        guard pages.indices.contains(pageIndex) else { return 0 }
        return pages[pageIndex].range.location
    }

    func progressFraction(forPageIndex pageIndex: Int) -> Double {
        guard !pages.isEmpty else { return 0 }
        if pages.count == 1 { return 1.0 }
        return Double(min(max(0, pageIndex), pages.count - 1)) / Double(pages.count - 1)
    }
}
