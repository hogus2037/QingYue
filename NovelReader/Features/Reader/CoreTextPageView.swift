import SwiftUI
import UIKit
import CoreText

final class CoreTextCanvasView: UIView {
    var prebuiltFrame: CTFrame? {
        didSet { setNeedsDisplay() }
    }
    var attributedSlice: NSAttributedString = NSAttributedString() {
        didSet { setNeedsDisplay() }
    }
    var contentRect: CGRect = .zero {
        didSet { setNeedsDisplay() }
    }
    var headerText: String = "" {
        didSet { setNeedsDisplay() }
    }
    var footerLeftText: String = "" {
        didSet { setNeedsDisplay() }
    }
    var footerRightText: String = "" {
        didSet { setNeedsDisplay() }
    }
    var theme: ReaderTheme = .warmPaper {
        didSet {
            backgroundColor = theme.uiBackgroundColor
            setNeedsDisplay()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        backgroundColor = theme.uiBackgroundColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }

        theme.uiBackgroundColor.setFill()
        ctx.fill(rect)

        // CoreText body slice only — header & footer status bar are rendered as a fixed overlay in ReaderContainerView
        // so time and chapter progress stay rock-solid while pages slide or curl.
        guard contentRect.width > 10, contentRect.height > 10 else { return }

        if let prebuiltFrame {
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.translateBy(x: contentRect.minX, y: contentRect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
            CTFrameDraw(prebuiltFrame, ctx)
            ctx.restoreGState()
            return
        }

        guard attributedSlice.length > 0 else { return }
        ctx.saveGState()
        ctx.textMatrix = .identity
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1.0, y: -1.0)

        let flippedRect = CGRect(
            x: contentRect.minX,
            y: bounds.height - contentRect.maxY,
            width: contentRect.width,
            height: contentRect.height
        )
        let path = CGPath(rect: flippedRect, transform: nil)
        let framesetter = CTFramesetterCreateWithAttributedString(attributedSlice)
        let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(0, attributedSlice.length), path, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}

final class ChapterTransitionPageViewController: UIViewController {
    enum Direction {
        case previous
        case next
    }

    let direction: Direction
    private let theme: ReaderTheme

    init(direction: Direction, theme: ReaderTheme) {
        self.direction = direction
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = theme.uiBackgroundColor

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.color = theme.uiSecondaryTextColor
        spinner.startAnimating()

        let label = UILabel()
        label.text = direction == .next ? "正在进入下一章…" : "正在返回上一章…"
        label.font = .systemFont(ofSize: 14, weight: .regular)
        label.textColor = theme.uiSecondaryTextColor

        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(label)
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }
}

final class SinglePageViewController: UIViewController {
    let chapterId: String
    let pageIndex: Int
    private(set) var layoutId: UUID
    let canvasView = CoreTextCanvasView()

    init(
        pageIndex: Int,
        layout: ChapterLayout,
        bookTitle: String,
        theme: ReaderTheme
    ) {
        self.chapterId = layout.chapterId
        self.pageIndex = pageIndex
        self.layoutId = layout.id
        super.init(nibName: nil, bundle: nil)
        configure(layout: layout, bookTitle: bookTitle, theme: theme, force: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = canvasView
    }

    func configure(layout: ChapterLayout, bookTitle: String, theme: ReaderTheme, force: Bool = false) {
        if !force && layoutId == layout.id && canvasView.theme == theme {
            return
        }
        layoutId = layout.id
        canvasView.theme = theme
        canvasView.contentRect = layout.contentRect

        if layout.pages.indices.contains(pageIndex) {
            let slice = layout.pages[pageIndex]
            canvasView.prebuiltFrame = slice.ctFrame
            if slice.ctFrame == nil, NSMaxRange(slice.range) <= layout.attributedText.length {
                canvasView.attributedSlice = layout.attributedText.attributedSubstring(from: slice.range)
            } else {
                canvasView.attributedSlice = NSAttributedString()
            }
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func currentClockString() -> String {
        clockFormatter.string(from: Date())
    }
}

struct PagedReaderContainer: UIViewControllerRepresentable {
    let layout: ChapterLayout
    let previousLayout: ChapterLayout?
    let nextLayout: ChapterLayout?
    let bookTitle: String
    let theme: ReaderTheme
    let pageTurnStyle: PageTurnStyle
    let hasPreviousChapter: Bool
    let hasNextChapter: Bool
    let pageResetToken: UUID
    let suppressTapUntil: Date
    @Binding var currentPageIndex: Int
    let onTapCenter: () -> Void
    let onUserInteraction: () -> Void
    let onCommitAdjacentChapter: (String, Int) -> Void
    let onRequestPreviousChapter: () -> Void
    let onRequestNextChapter: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let transition: UIPageViewController.TransitionStyle = (pageTurnStyle == .curl) ? .pageCurl : .scroll
        let pvc = UIPageViewController(transitionStyle: transition, navigationOrientation: .horizontal)
        pvc.dataSource = context.coordinator
        pvc.delegate = context.coordinator
        pvc.view.backgroundColor = theme.uiBackgroundColor

        // Disable UIPageViewController's built-in tap recognizer in curl mode so our 3-zone tap handler is authoritative.
        for gesture in pvc.gestureRecognizers where gesture is UITapGestureRecognizer {
            gesture.isEnabled = false
        }

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        pvc.view.addGestureRecognizer(tap)

        context.coordinator.pageViewController = pvc
        context.coordinator.setPage(in: layout, index: currentPageIndex, animated: false)
        return pvc
    }

    func updateUIViewController(_ uiViewController: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        uiViewController.view.backgroundColor = theme.uiBackgroundColor

        let currentVC = uiViewController.viewControllers?.first
        let isOnTransitionPage = currentVC is ChapterTransitionPageViewController
        let displayedVC = currentVC as? SinglePageViewController

        let themeChanged = context.coordinator.lastTheme != theme
        let layoutChanged = context.coordinator.lastLayout != layout || themeChanged
        let resetRequested = context.coordinator.lastResetToken != pageResetToken

        if themeChanged {
            context.coordinator.clearCache()
        }

        // Fast-path: seamless swipe/tap already landed on the exact target (layoutId, pageIndex) with matching styling!
        // Do NOT call setViewControllers — eliminates the visible flash/refresh completely.
        if !themeChanged && !resetRequested,
           let displayedVC,
           displayedVC.layoutId == layout.id,
           displayedVC.pageIndex == currentPageIndex {
            context.coordinator.lastLayout = layout
            context.coordinator.lastTheme = theme
            context.coordinator.isTriggeringChapterTurn = false
            return
        }

        if layoutChanged || resetRequested {
            context.coordinator.lastLayout = layout
            context.coordinator.lastTheme = theme
            context.coordinator.lastContentRect = layout.contentRect
            context.coordinator.lastPageCount = layout.pageCount
            context.coordinator.lastResetToken = pageResetToken
            context.coordinator.isAnimatingProgrammaticTurn = false
            context.coordinator.isTriggeringChapterTurn = false
            context.coordinator.setPage(
                in: layout,
                index: currentPageIndex,
                animated: resetRequested && isOnTransitionPage,
                direction: .reverse
            )
            return
        }

        let pageChanged = !isOnTransitionPage && displayedVC?.pageIndex != currentPageIndex
        if pageChanged && !context.coordinator.isAnimatingProgrammaticTurn {
            let direction: UIPageViewController.NavigationDirection =
                (displayedVC?.pageIndex ?? 0) <= currentPageIndex ? .forward : .reverse
            context.coordinator.setPage(in: layout, index: currentPageIndex, animated: true, direction: direction)
        }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PagedReaderContainer
        weak var pageViewController: UIPageViewController?
        var lastLayout: ChapterLayout?
        var lastTheme: ReaderTheme?
        var lastContentRect: CGRect = .zero
        var lastPageCount: Int = 0
        var lastResetToken: UUID
        var isAnimatingProgrammaticTurn = false
        var isTriggeringChapterTurn = false

        // Lightweight in-memory page view controller cache keyed by "chapterId#pageIndex"
        private var vcCache: [String: SinglePageViewController] = [:]
        private var vcCacheOrder: [String] = []
        private let maxCachedPages = 16

        init(parent: PagedReaderContainer) {
            self.parent = parent
            self.lastLayout = parent.layout
            self.lastTheme = parent.theme
            self.lastContentRect = parent.layout.contentRect
            self.lastPageCount = parent.layout.pageCount
            self.lastResetToken = parent.pageResetToken
        }

        func clearCache() {
            vcCache.removeAll()
            vcCacheOrder.removeAll()
        }

        private func layout(for chapterId: String) -> ChapterLayout? {
            if parent.layout.chapterId == chapterId { return parent.layout }
            if parent.previousLayout?.chapterId == chapterId { return parent.previousLayout }
            if parent.nextLayout?.chapterId == chapterId { return parent.nextLayout }
            return nil
        }

        func makePageVC(in targetLayout: ChapterLayout, index: Int) -> SinglePageViewController? {
            guard targetLayout.pages.indices.contains(index) else { return nil }
            let key = "\(targetLayout.chapterId)#\(index)"
            // Reuse cached VC if it is not currently mounted in UIPageViewController
            if let cached = vcCache[key], cached.parent == nil {
                cached.configure(layout: targetLayout, bookTitle: parent.bookTitle, theme: parent.theme)
                return cached
            }
            let vc = SinglePageViewController(
                pageIndex: index,
                layout: targetLayout,
                bookTitle: parent.bookTitle,
                theme: parent.theme
            )
            vcCache[key] = vc
            vcCacheOrder.removeAll(where: { $0 == key })
            vcCacheOrder.append(key)
            if vcCacheOrder.count > maxCachedPages {
                let oldest = vcCacheOrder.removeFirst()
                if vcCache[oldest]?.parent == nil {
                    vcCache.removeValue(forKey: oldest)
                }
            }
            return vc
        }

        func setPage(
            in targetLayout: ChapterLayout,
            index: Int,
            animated: Bool,
            direction: UIPageViewController.NavigationDirection = .forward,
            completion: (() -> Void)? = nil
        ) {
            guard let pvc = pageViewController else { return }
            let clamped = min(max(0, index), max(0, targetLayout.pageCount - 1))
            guard let vc = makePageVC(in: targetLayout, index: clamped) else { return }
            if animated {
                isAnimatingProgrammaticTurn = true
                pvc.setViewControllers([vc], direction: direction, animated: true) { [weak self] _ in
                    self?.isAnimatingProgrammaticTurn = false
                    completion?()
                }
            } else {
                isAnimatingProgrammaticTurn = false
                pvc.setViewControllers([vc], direction: direction, animated: false)
                completion?()
            }
        }

        private func transitionToChapterBoundary(_ direction: ChapterTransitionPageViewController.Direction) {
            guard !isTriggeringChapterTurn else { return }
            isTriggeringChapterTurn = true
            if let pvc = pageViewController {
                let placeholder = ChapterTransitionPageViewController(direction: direction, theme: parent.theme)
                let navDir: UIPageViewController.NavigationDirection = (direction == .next) ? .forward : .reverse
                pvc.setViewControllers([placeholder], direction: navDir, animated: true)
            }
            if direction == .next {
                parent.onRequestNextChapter()
            } else {
                parent.onRequestPreviousChapter()
            }
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? SinglePageViewController,
                  let vcLayout = layout(for: vc.chapterId) else { return nil }

            if vc.pageIndex > 0 {
                return makePageVC(in: vcLayout, index: vc.pageIndex - 1)
            }

            // Seamless cross-chapter backward swipe directly into cached previous chapter's last page!
            if vc.chapterId == parent.layout.chapterId {
                if let prevLayout = parent.previousLayout, prevLayout.pageCount > 0 {
                    return makePageVC(in: prevLayout, index: prevLayout.pageCount - 1)
                }
                if parent.hasPreviousChapter {
                    return ChapterTransitionPageViewController(direction: .previous, theme: parent.theme)
                }
            }
            return nil
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let vc = viewController as? SinglePageViewController,
                  let vcLayout = layout(for: vc.chapterId) else { return nil }

            if vc.pageIndex + 1 < vcLayout.pageCount {
                return makePageVC(in: vcLayout, index: vc.pageIndex + 1)
            }

            // Seamless cross-chapter forward swipe directly into cached next chapter's first page!
            if vc.chapterId == parent.layout.chapterId {
                if let nextLayout = parent.nextLayout, nextLayout.pageCount > 0 {
                    return makePageVC(in: nextLayout, index: 0)
                }
                if parent.hasNextChapter {
                    return ChapterTransitionPageViewController(direction: .next, theme: parent.theme)
                }
            }
            return nil
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed else { return }
            parent.onUserInteraction()

            if let boundary = pageViewController.viewControllers?.first as? ChapterTransitionPageViewController {
                guard !isTriggeringChapterTurn else { return }
                isTriggeringChapterTurn = true
                if boundary.direction == .next {
                    parent.onRequestNextChapter()
                } else {
                    parent.onRequestPreviousChapter()
                }
                return
            }

            if let vc = pageViewController.viewControllers?.first as? SinglePageViewController {
                if vc.chapterId != parent.layout.chapterId {
                    // User swiped seamlessly into an adjacent cached chapter — commit synchronously with zero flash!
                    lastContentRect = parent.layout.contentRect
                    parent.onCommitAdjacentChapter(vc.chapterId, vc.pageIndex)
                } else if parent.currentPageIndex != vc.pageIndex {
                    // Update synchronously on main thread to eliminate 1-frame race/bounce in updateUIViewController.
                    parent.currentPageIndex = vc.pageIndex
                }
            }
        }

        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard Date() >= parent.suppressTapUntil else { return }
            guard let view = gesture.view else { return }
            let location = gesture.location(in: view)
            let ratio = location.x / max(1, view.bounds.width)

            parent.onUserInteraction()

            if ratio < 0.30 {
                goPreviousPage()
            } else if ratio > 0.65 {
                goNextPage()
            } else {
                parent.onTapCenter()
            }
        }

        private func goPreviousPage() {
            if parent.currentPageIndex > 0 {
                let target = parent.currentPageIndex - 1
                setPage(in: parent.layout, index: target, animated: true, direction: .reverse)
                parent.currentPageIndex = target
            } else if let prevLayout = parent.previousLayout, prevLayout.pageCount > 0 {
                let targetIndex = prevLayout.pageCount - 1
                setPage(in: prevLayout, index: targetIndex, animated: true, direction: .reverse) { [weak self] in
                    self?.parent.onCommitAdjacentChapter(prevLayout.chapterId, targetIndex)
                }
            } else if parent.hasPreviousChapter {
                transitionToChapterBoundary(.previous)
            } else {
                parent.onRequestPreviousChapter()
            }
        }

        private func goNextPage() {
            if parent.currentPageIndex + 1 < parent.layout.pageCount {
                let target = parent.currentPageIndex + 1
                setPage(in: parent.layout, index: target, animated: true, direction: .forward)
                parent.currentPageIndex = target
            } else if let nextLayout = parent.nextLayout, nextLayout.pageCount > 0 {
                setPage(in: nextLayout, index: 0, animated: true, direction: .forward) { [weak self] in
                    self?.parent.onCommitAdjacentChapter(nextLayout.chapterId, 0)
                }
            } else if parent.hasNextChapter {
                transitionToChapterBoundary(.next)
            } else {
                parent.onRequestNextChapter()
            }
        }
    }
}
