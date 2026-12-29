import Foundation

// MARK: - Core Format & Document Models

public enum BookFormatKind: String, Codable, Hashable, CaseIterable, Sendable {
    case txt
    case epub
    case pdf
    case cbz
}

public enum BookRenderMode: String, Codable, Hashable, Sendable {
    /// Text-based reflowable formats rendered by CoreText pagination (TXT, EPUB, etc.).
    case reflowable
    /// Fixed-layout page formats rendered natively page-by-page (PDF, comics, etc.).
    case fixedPage
}

public enum BookContentBlock: Codable, Hashable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case quote(String)
    case image(resourcePath: String, caption: String?)

    public var plainText: String? {
        switch self {
        case .heading(_, let text), .paragraph(let text), .quote(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .image(_, let caption):
            guard let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty else {
                return nil
            }
            return "[\(caption)]"
        }
    }
}

public struct ParsedBookChapter: Codable, Hashable, Sendable {
    public var title: String
    public var blocks: [BookContentBlock]

    public init(title: String, blocks: [BookContentBlock]) {
        self.title = title
        self.blocks = blocks
    }

    public init(title: String, plainText: String) {
        self.title = title
        let paragraphs = plainText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        self.blocks = paragraphs.map { .paragraph($0) }
    }

    /// Plain-text projection suitable for pure-text pagination engines.
    public var plainText: String {
        blocks.compactMap(\.plainText).joined(separator: "\n\n")
    }
}

public struct ParsedBookResource: Hashable, Sendable {
    public var path: String
    public var mediaType: String
    public var data: Data

    public init(path: String, mediaType: String, data: Data) {
        self.path = path
        self.mediaType = mediaType
        self.data = data
    }
}

public struct ParsedBookDocument: Sendable {
    public var format: BookFormatKind
    public var renderMode: BookRenderMode
    public var title: String
    public var author: String?
    public var intro: String?
    public var coverData: Data?
    public var coverExtension: String?
    /// Page count for fixed-page formats (e.g. PDF, CBZ); `nil` for reflowable formats.
    public var pageCount: Int?
    /// True when the document declares right-to-left reading direction (e.g. Manga CBZ `ComicInfo.xml`).
    public var isRightToLeft: Bool
    public var chapters: [ParsedBookChapter]
    /// Embedded binary assets keyed by normalized archive path (e.g. EPUB inline images).
    public var resources: [String: ParsedBookResource]

    public init(
        format: BookFormatKind,
        renderMode: BookRenderMode,
        title: String,
        author: String? = nil,
        intro: String? = nil,
        coverData: Data? = nil,
        coverExtension: String? = nil,
        pageCount: Int? = nil,
        isRightToLeft: Bool = false,
        chapters: [ParsedBookChapter] = [],
        resources: [String: ParsedBookResource] = [:]
    ) {
        self.format = format
        self.renderMode = renderMode
        self.title = title
        self.author = author
        self.intro = intro
        self.coverData = coverData
        self.coverExtension = coverExtension
        self.pageCount = pageCount
        self.isRightToLeft = isRightToLeft
        self.chapters = chapters
        self.resources = resources
    }
}

// MARK: - Options, Errors & Parser Protocol

public struct BookFormatParseOptions: Sendable {
    /// Optional custom regex patterns for TXT chapter splitting (aligns with Legado `txtTocRule`).
    public var txtChapterRulePatterns: [String]?
    /// Fallback chunk size in characters when TXT contains fewer than 2 chapter headings.
    public var txtFallbackChunkSize: Int
    /// Whether to collect inline binary resources (such as EPUB chapter images) into `ParsedBookDocument.resources`.
    public var includeInlineResources: Bool

    public static let `default` = BookFormatParseOptions()

    public init(
        txtChapterRulePatterns: [String]? = nil,
        txtFallbackChunkSize: Int = 8_000,
        includeInlineResources: Bool = true
    ) {
        self.txtChapterRulePatterns = txtChapterRulePatterns
        self.txtFallbackChunkSize = max(500, txtFallbackChunkSize)
        self.includeInlineResources = includeInlineResources
    }
}

public enum BookFormatError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case emptyContent
    case invalidArchive(String)
    case invalidDocument(format: BookFormatKind, reason: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return "暂不支持 .\(ext) 格式，目前支持导入 TXT、EPUB、PDF 和 CBZ 电子书"
        case .emptyContent:
            return "文件内容为空，未能解析出正文"
        case .invalidArchive(let reason):
            return "压缩包解析失败：\(reason)"
        case .invalidDocument(let format, let reason):
            return "\(format.rawValue.uppercased()) 解析失败：\(reason)"
        }
    }
}

public protocol BookFormatParser: Sendable {
    var format: BookFormatKind { get }
    var supportedExtensions: Set<String> { get }
    func canParse(data: Data, filename: String) -> Bool
    func parse(data: Data, filename: String, options: BookFormatParseOptions) throws -> ParsedBookDocument
}

public extension BookFormatParser {
    func canParse(data: Data, filename: String) -> Bool {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }
}
