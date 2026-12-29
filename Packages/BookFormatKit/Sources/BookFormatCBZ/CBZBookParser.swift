import BookFormatCore
import Foundation

/// Optional metadata parsed from `ComicInfo.xml` inside a CBZ archive.
public struct CBZComicInfo: Equatable, Hashable, Sendable {
    public var title: String?
    public var series: String?
    public var number: String?
    public var writer: String?
    public var penciller: String?
    public var summary: String?
    public var isMangaRightToLeft: Bool

    public init(
        title: String? = nil,
        series: String? = nil,
        number: String? = nil,
        writer: String? = nil,
        penciller: String? = nil,
        summary: String? = nil,
        isMangaRightToLeft: Bool = false
    ) {
        self.title = title
        self.series = series
        self.number = number
        self.writer = writer
        self.penciller = penciller
        self.summary = summary
        self.isMangaRightToLeft = isMangaRightToLeft
    }

    public var displayTitle: String? {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let series = series?.trimmingCharacters(in: .whitespacesAndNewlines), !series.isEmpty {
            if let num = number?.trimmingCharacters(in: .whitespacesAndNewlines), !num.isEmpty {
                return "\(series) #\(num)"
            }
            return series
        }
        return nil
    }

    public var displayAuthor: String? {
        let w = writer?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let w, !w.isEmpty { return w }
        let p = penciller?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p, !p.isEmpty { return p }
        return nil
    }
}

/// Lazy on-demand page reader for CBZ archives so large comic books never decode all images into RAM at once.
public final class CBZArchiveReader: @unchecked Sendable {
    public static let supportedImageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "heic", "heif", "bmp"
    ]

    private let archive: MinimalZipArchive
    public let pageEntries: [MinimalZipArchive.Entry]
    public let comicInfo: CBZComicInfo?

    public var pageCount: Int { pageEntries.count }

    public convenience init(fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        try self.init(data: data)
    }

    public init(data: Data) throws {
        let archive = try MinimalZipArchive(data: data)
        self.archive = archive

        let filtered = archive.entries.filter { entry in
            let path = entry.path
            guard !path.hasSuffix("/") else { return false }
            let components = path.split(separator: "/")
            for comp in components {
                if comp == "__MACOSX" || comp.hasPrefix(".") {
                    return false
                }
            }
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            return Self.supportedImageExtensions.contains(ext)
        }

        // Natural numeric sort: `page_2.jpg` comes before `page_10.jpg`.
        self.pageEntries = filtered.sorted { lhs, rhs in
            lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }

        if let infoEntry = archive.entries.first(where: {
            URL(fileURLWithPath: $0.path).lastPathComponent.lowercased() == "comicinfo.xml"
        }), let xmlData = try? archive.readData(for: infoEntry) {
            self.comicInfo = ComicInfoXMLParser.parse(data: xmlData)
        } else {
            self.comicInfo = nil
        }
    }

    public func pageName(at index: Int) -> String {
        guard pageEntries.indices.contains(index) else { return "第 \(index + 1) 页" }
        return URL(fileURLWithPath: pageEntries[index].path).lastPathComponent
    }

    public func imageData(at index: Int) throws -> Data {
        guard pageEntries.indices.contains(index) else {
            throw BookFormatError.invalidDocument(format: .cbz, reason: "页码越界（\(index + 1)/\(pageEntries.count)）")
        }
        return try archive.readData(for: pageEntries[index])
    }
}

/// Zero-dependency CBZ comic archive parser (`BookFormatParser` plugin).
public struct CBZBookParser: BookFormatParser {
    public let format: BookFormatKind = .cbz
    public let supportedExtensions: Set<String> = ["cbz"]

    public init() {}

    public func parse(
        data: Data,
        filename: String,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        let reader = try CBZArchiveReader(data: data)
        guard reader.pageCount > 0 else {
            throw BookFormatError.invalidDocument(format: .cbz, reason: "压缩包内未找到支持的图片页面")
        }

        let fallbackTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = reader.comicInfo?.displayTitle ?? (fallbackTitle.isEmpty ? "本地 CBZ" : fallbackTitle)
        let author = reader.comicInfo?.displayAuthor ?? "本地 CBZ"
        let intro = reader.comicInfo?.summary ?? "本地 CBZ 漫画（共 \(reader.pageCount) 页）"

        let coverData = try? reader.imageData(at: 0)
        let coverExt = URL(fileURLWithPath: reader.pageEntries[0].path).pathExtension.lowercased()

        return ParsedBookDocument(
            format: .cbz,
            renderMode: .fixedPage,
            title: title,
            author: author,
            intro: intro,
            coverData: coverData,
            coverExtension: coverExt.isEmpty ? "jpg" : coverExt,
            pageCount: reader.pageCount,
            isRightToLeft: reader.comicInfo?.isMangaRightToLeft ?? false,
            chapters: [],
            resources: [:]
        )
    }
}

// MARK: - ComicInfo.xml Parser

private final class ComicInfoXMLParser: NSObject, XMLParserDelegate {
    private var info = CBZComicInfo()
    private var currentText = ""

    static func parse(data: Data) -> CBZComicInfo {
        let delegate = ComicInfoXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.info
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            switch local {
            case "title": info.title = trimmed
            case "series": info.series = trimmed
            case "number": info.number = trimmed
            case "writer": info.writer = trimmed
            case "penciller": info.penciller = trimmed
            case "summary": info.summary = trimmed
            case "manga":
                let lower = trimmed.lowercased()
                info.isMangaRightToLeft = (lower == "yes" || lower == "yesandrighttoleft")
            default:
                break
            }
        }
        currentText = ""
    }
}
