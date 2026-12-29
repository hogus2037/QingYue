import BookFormatCore
import Foundation

/// Pure-Swift EPUB 2 & EPUB 3 parser extracting OPF metadata, cover image, NCX/Nav chapter titles,
/// structured content blocks (headings, paragraphs, quotes, inline images), and embedded image resources.
public struct EPUBBookParser: BookFormatParser {
    public let format: BookFormatKind = .epub
    public let supportedExtensions: Set<String> = ["epub"]

    public init() {}

    public func canParse(data: Data, filename: String) -> Bool {
        if URL(fileURLWithPath: filename).pathExtension.lowercased() == "epub" {
            return true
        }
        // Check ZIP magic header PK\x03\x04
        return data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04
            && (try? MinimalZipArchive(data: data).entry(named: "META-INF/container.xml")) != nil
    }

    public func parse(
        data: Data,
        filename: String,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        let archive = try MinimalZipArchive(data: data)

        // 1. Locate OPF package document
        var opfPath: String?
        if let containerData = try archive.readData(named: "META-INF/container.xml") {
            opfPath = ContainerXMLParser.parseRootfilePath(from: containerData)
        }
        if opfPath == nil {
            opfPath = archive.entries.first { $0.path.lowercased().hasSuffix(".opf") }?.path
        }
        guard let opfPath,
              let opfData = try archive.readData(named: opfPath) else {
            throw BookFormatError.invalidDocument(format: .epub, reason: "找不到 OPF 元数据文件")
        }

        let opfDir = Self.parentDirectory(of: opfPath)
        let opf = OPFPackageParser.parse(data: opfData)

        let fallbackTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (opf.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? opf.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (fallbackTitle.isEmpty ? "本地 EPUB" : fallbackTitle)
        let author = opf.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let intro = opf.bookDescription.map { raw in
            raw.contains("<")
                ? HTMLBlockExtractor.extractBlocks(fromHTML: raw).compactMap(\.plainText).joined(separator: "\n")
                : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2. Extract cover image
        var coverData: Data?
        var coverExt: String?
        var coverHref: String?
        if let coverId = opf.coverItemId, let item = opf.manifest[coverId] {
            coverHref = item.href
        } else if let coverItem = opf.manifest.values.first(where: { $0.properties?.contains("cover-image") == true }) {
            coverHref = coverItem.href
        } else if let guess = opf.manifest.values.first(where: {
            $0.mediaType.hasPrefix("image/") && ($0.id.lowercased().contains("cover") || $0.href.lowercased().contains("cover"))
        }) {
            coverHref = guess.href
        }
        if let coverHref {
            let fullCoverPath = Self.resolveRelativePath(coverHref, relativeTo: opfDir)
            if let bytes = try? archive.readData(named: fullCoverPath), !bytes.isEmpty {
                coverData = bytes
                let ext = URL(fileURLWithPath: fullCoverPath).pathExtension.lowercased()
                coverExt = ext.isEmpty ? "jpg" : ext
            }
        }

        // 3. Parse NCX & EPUB3 Nav titles
        var hrefTitleMap: [String: String] = [:]

        let ncxItem = opf.spineTocId.flatMap { opf.manifest[$0] }
            ?? opf.manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" || $0.href.lowercased().hasSuffix(".ncx") })
        if let ncxItem {
            let ncxPath = Self.resolveRelativePath(ncxItem.href, relativeTo: opfDir)
            if let ncxData = try? archive.readData(named: ncxPath) {
                let ncxDir = Self.parentDirectory(of: ncxPath)
                for (src, label) in NCXParser.parse(data: ncxData) {
                    let cleanSrc = src.components(separatedBy: "#").first ?? src
                    let resolved = Self.resolveRelativePath(cleanSrc, relativeTo: ncxDir).lowercased()
                    if hrefTitleMap[resolved] == nil {
                        hrefTitleMap[resolved] = label
                    }
                }
            }
        }

        if let navItem = opf.manifest.values.first(where: { $0.properties?.contains("nav") == true }) {
            let navPath = Self.resolveRelativePath(navItem.href, relativeTo: opfDir)
            if let navData = try? archive.readData(named: navPath) {
                let navDir = Self.parentDirectory(of: navPath)
                let navHTML = TextEncodingDetector.decode(navData)
                for (href, label) in Self.parseNavLinks(navHTML) {
                    let cleanHref = href.components(separatedBy: "#").first ?? href
                    let resolved = Self.resolveRelativePath(cleanHref, relativeTo: navDir).lowercased()
                    if hrefTitleMap[resolved] == nil {
                        hrefTitleMap[resolved] = label
                    }
                }
            }
        }

        // 4. Walk spine items & extract structured blocks + referenced inline images
        var chapters: [ParsedBookChapter] = []
        chapters.reserveCapacity(opf.spineIdRefs.count)
        var resources: [String: ParsedBookResource] = [:]
        let mediaTypeByPath: [String: String] = Dictionary(
            uniqueKeysWithValues: opf.manifest.values.map {
                (Self.resolveRelativePath($0.href, relativeTo: opfDir).lowercased(), $0.mediaType)
            }
        )

        for idref in opf.spineIdRefs {
            guard let item = opf.manifest[idref] else { continue }
            let fullPath = Self.resolveRelativePath(item.href, relativeTo: opfDir)
            guard let itemData = try? archive.readData(named: fullPath), !itemData.isEmpty else { continue }

            let itemDir = Self.parentDirectory(of: fullPath)
            let html = TextEncodingDetector.decode(itemData)
            let blocks = HTMLBlockExtractor.extractBlocks(fromHTML: html) { imgSrc in
                Self.resolveRelativePath(imgSrc, relativeTo: itemDir)
            }

            let chapter = ParsedBookChapter(
                title: hrefTitleMap[fullPath.lowercased()]
                    ?? Self.extractHTMLHeading(from: html)
                    ?? "第 \(chapters.count + 1) 章",
                blocks: blocks
            )
            let hasImages = blocks.contains { if case .image = $0 { return true }; return false }
            let textLen = chapter.plainText.count
            guard textLen >= 20 || (hasImages && textLen > 0) else { continue }

            if options.includeInlineResources {
                for block in blocks {
                    if case .image(let resPath, _) = block,
                       resources[resPath] == nil,
                       let imgBytes = try? archive.readData(named: resPath), !imgBytes.isEmpty {
                        let mime = mediaTypeByPath[resPath.lowercased()] ?? "image/jpeg"
                        resources[resPath] = ParsedBookResource(path: resPath, mediaType: mime, data: imgBytes)
                    }
                }
            }
            chapters.append(chapter)
        }

        guard !chapters.isEmpty else {
            throw BookFormatError.invalidDocument(format: .epub, reason: "未在书脊中找到有效章节正文")
        }

        return ParsedBookDocument(
            format: .epub,
            renderMode: .reflowable,
            title: title,
            author: (author?.isEmpty == false) ? author : "本地 EPUB",
            intro: intro,
            coverData: coverData,
            coverExtension: coverExt,
            pageCount: nil,
            chapters: chapters,
            resources: resources
        )
    }

    // MARK: - Helpers

    private static func parentDirectory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    private static func resolveRelativePath(_ href: String, relativeTo dir: String) -> String {
        let decodedHref = href.removingPercentEncoding ?? href
        let combined = dir.isEmpty ? decodedHref : "\(dir)/\(decodedHref)"
        var stack: [String] = []
        for comp in combined.split(separator: "/") {
            if comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(String(comp))
            }
        }
        return stack.joined(separator: "/")
    }

    private static func extractHTMLHeading(from html: String) -> String? {
        for tag in ["h1", "h2", "h3", "title"] {
            let pattern = "<\(tag)[^>]*>(.*?)</\(tag)>"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
               let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)) {
                let inner = (html as NSString).substring(with: match.range(at: 1))
                let plain = HTMLBlockExtractor.stripTagsAndDecode(inner).trimmingCharacters(in: .whitespacesAndNewlines)
                if !plain.isEmpty && plain.count <= 80 {
                    return plain
                }
            }
        }
        return nil
    }

    private static func parseNavLinks(_ html: String) -> [(href: String, label: String)] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<a[^>]+href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return []
        }
        let ns = html as NSString
        var out: [(String, String)] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let href = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = HTMLBlockExtractor.stripTagsAndDecode(ns.substring(with: match.range(at: 2)))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !href.isEmpty && !label.isEmpty {
                out.append((href, label))
            }
        }
        return out
    }
}

// MARK: - Lightweight XML Parsers

private final class ContainerXMLParser: NSObject, XMLParserDelegate {
    private var rootfilePath: String?

    static func parseRootfilePath(from data: Data) -> String? {
        let delegate = ContainerXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rootfilePath
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "rootfile", let path = attributeDict["full-path"], !path.isEmpty {
            rootfilePath = path
        }
    }
}

private final class OPFPackageParser: NSObject, XMLParserDelegate {
    struct ManifestItem {
        let id: String
        let href: String
        let mediaType: String
        let properties: String?
    }

    var title: String?
    var author: String?
    var bookDescription: String?
    var coverItemId: String?
    var manifest: [String: ManifestItem] = [:]
    var spineIdRefs: [String] = []
    var spineTocId: String?

    private var currentText = ""

    static func parse(data: Data) -> OPFPackageParser {
        let delegate = OPFPackageParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        currentText = ""

        switch local {
        case "meta":
            if attributeDict["name"]?.lowercased() == "cover",
               let content = attributeDict["content"], !content.isEmpty {
                coverItemId = content
            }
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest[id] = ManifestItem(
                    id: id,
                    href: href,
                    mediaType: attributeDict["media-type"] ?? "",
                    properties: attributeDict["properties"]
                )
            }
        case "spine":
            if let toc = attributeDict["toc"], !toc.isEmpty {
                spineTocId = toc
            }
        case "itemref":
            if let idref = attributeDict["idref"],
               attributeDict["linear"]?.lowercased() != "no" {
                spineIdRefs.append(idref)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            switch local {
            case "title":
                if title == nil { title = trimmed }
            case "creator":
                if author == nil { author = trimmed }
            case "description":
                if bookDescription == nil { bookDescription = trimmed }
            default:
                break
            }
        }
        currentText = ""
    }
}

private final class NCXParser: NSObject, XMLParserDelegate {
    private var results: [(src: String, label: String)] = []
    private var inNavPoint = false
    private var inText = false
    private var currentLabel = ""
    private var currentSrc = ""

    static func parse(data: Data) -> [(src: String, label: String)] {
        let delegate = NCXParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.results
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        switch local {
        case "navpoint":
            inNavPoint = true
            currentLabel = ""
            currentSrc = ""
        case "text":
            if inNavPoint { inText = true }
        case "content":
            if inNavPoint, let src = attributeDict["src"], !src.isEmpty {
                currentSrc = src
                if !currentLabel.isEmpty {
                    results.append((currentSrc, currentLabel))
                    currentLabel = ""
                    currentSrc = ""
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText { currentLabel.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last?.lowercased() ?? elementName.lowercased()
        if local == "text" {
            inText = false
            currentLabel = currentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if local == "navpoint" {
            if !currentLabel.isEmpty && !currentSrc.isEmpty {
                results.append((currentSrc, currentLabel))
            }
            inNavPoint = false
            currentLabel = ""
            currentSrc = ""
        }
    }
}
