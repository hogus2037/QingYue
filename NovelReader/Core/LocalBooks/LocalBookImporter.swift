import CryptoKit
import Foundation
import PDFKit
import UIKit

struct ParsedLocalBook: Sendable {
    var title: String
    var author: String?
    var intro: String?
    var coverData: Data?
    var coverExtension: String?
    var chapters: [(title: String, body: String)]
}

enum LocalBookImportError: LocalizedError {
    case unsupportedFormat(String)
    case emptyContent
    case invalidEPUB(String)
    case invalidPDF(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let ext):
            return "暂不支持 .\(ext) 格式，目前支持导入 TXT、EPUB 和 PDF 电子书"
        case .emptyContent:
            return "文件内容为空，未能解析出正文"
        case .invalidEPUB(let reason):
            return "EPUB 解析失败：\(reason)"
        case .invalidPDF(let reason):
            return "PDF 解析失败：\(reason)"
        }
    }
}

enum LocalBookImporter {

    /// Imports a local `.txt` or `.epub` file into SQLite and persists extracted EPUB covers on disk.
    static func importFile(at fileURL: URL, bookRepo: BookRepository) throws -> BookRecord {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: fileURL)
        return try importData(data, filename: fileURL.lastPathComponent, bookRepo: bookRepo)
    }

    static func importData(_ data: Data, filename: String, bookRepo: BookRepository) throws -> BookRecord {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        if ext == "pdf" {
            return try importPDF(data: data, filename: filename, bookRepo: bookRepo)
        }
        let parsed: ParsedLocalBook
        switch ext {
        case "txt", "text", "":
            parsed = try parseTXT(data: data, filename: filename)
        case "epub":
            parsed = try parseEPUB(data: data, filename: filename)
        default:
            throw LocalBookImportError.unsupportedFormat(ext)
        }

        guard !parsed.chapters.isEmpty else {
            throw LocalBookImportError.emptyContent
        }

        let digest = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let bookId = "local:\(digest)"
        let now = Date().timeIntervalSince1970

        var coverFileURLString: String?
        if let coverData = parsed.coverData, !coverData.isEmpty {
            coverFileURLString = saveLocalCover(
                data: coverData,
                bookId: digest,
                fileExtension: parsed.coverExtension ?? "jpg"
            )
        }

        let existing = try? bookRepo.fetchBook(id: bookId)
        let book = BookRecord(
            id: bookId,
            sourceId: "local",
            bookUrl: "local://\(ext.isEmpty ? "txt" : ext)/\(digest)",
            tocUrl: nil,
            title: parsed.title,
            author: parsed.author ?? (ext == "epub" ? "本地 EPUB" : "本地 TXT"),
            coverUrl: coverFileURLString ?? existing?.coverUrl,
            intro: parsed.intro,
            inBookshelf: true,
            isPinned: existing?.isPinned ?? false,
            totalChapters: parsed.chapters.count,
            latestChapterTitle: parsed.chapters.last?.title,
            lastReadAt: now,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
            deletedAt: nil,
            latestChapterAt: now
        )

        return try bookRepo.importLocalBook(book: book, chapters: parsed.chapters)
    }

    // MARK: - PDF Import

    static func importPDF(data: Data, filename: String, bookRepo: BookRepository) throws -> BookRecord {
        guard let document = PDFDocument(data: data) else {
            throw LocalBookImportError.invalidPDF("无法打开该 PDF 文件或文件已损坏")
        }
        if document.isLocked && !document.unlock(withPassword: "") {
            throw LocalBookImportError.invalidPDF("该 PDF 已加密，暂不支持受密码保护的文件")
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw LocalBookImportError.invalidPDF("PDF 页数为 0")
        }

        let digest = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let bookId = "local:pdf:\(digest)"
        let pdfFilename = "\(digest).pdf"
        try saveLocalPDF(data: data, filename: pdfFilename)

        let attrs = document.documentAttributes ?? [:]
        let metaTitle = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (metaTitle?.isEmpty == false) ? metaTitle! : (fallbackTitle.isEmpty ? "本地 PDF" : fallbackTitle)

        let metaAuthor = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (metaAuthor?.isEmpty == false) ? metaAuthor! : "本地 PDF"

        var coverURLString: String?
        if let firstPage = document.page(at: 0) {
            let thumb = firstPage.thumbnail(of: CGSize(width: 480, height: 660), for: .cropBox)
            if let jpegData = thumb.jpegData(compressionQuality: 0.85), !jpegData.isEmpty {
                coverURLString = saveLocalCover(data: jpegData, bookId: "pdf_\(digest)", fileExtension: "jpg")
            }
        }

        let now = Date().timeIntervalSince1970
        let existing = try? bookRepo.fetchBook(id: bookId)
        let book = BookRecord(
            id: bookId,
            sourceId: "local",
            bookUrl: "local://pdf/\(pdfFilename)",
            tocUrl: nil,
            title: title,
            author: author,
            coverUrl: coverURLString ?? existing?.coverUrl,
            intro: "本地 PDF 文档（共 \(pageCount) 页）",
            inBookshelf: true,
            isPinned: existing?.isPinned ?? false,
            totalChapters: pageCount,
            latestChapterTitle: "共 \(pageCount) 页",
            lastReadAt: now,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
            deletedAt: nil,
            latestChapterAt: now
        )
        try bookRepo.saveBook(book)
        return book
    }

    /// Removes sandbox PDF and local cover files when deleting a local book from the bookshelf.
    static func deleteLocalAssets(for book: BookRecord) {
        let fm = FileManager.default
        if let pdfURL = book.localPDFFileURL {
            try? fm.removeItem(at: pdfURL)
        }
        if let cover = book.coverUrl, cover.hasPrefix("file://"), let coverURL = URL(string: cover) {
            try? fm.removeItem(at: coverURL)
        }
    }

    private static func saveLocalPDF(data: Data, filename: String) throws {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw LocalBookImportError.invalidPDF("无法访问应用本地存储目录")
        }
        let dir = appSupport.appendingPathComponent("NovelReader/LocalPDFs", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(filename)
        try data.write(to: target, options: .atomic)
    }

    // MARK: - TXT Parsing

    static func parseTXT(data: Data, filename: String) throws -> ParsedLocalBook {
        let rawText = decodeText(data)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let trimmedAll = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAll.isEmpty else { throw LocalBookImportError.emptyContent }

        let baseTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = baseTitle.isEmpty ? "本地 TXT" : baseTitle

        let chapters = splitTXTIntoChapters(rawText)
        return ParsedLocalBook(
            title: title,
            author: "本地 TXT",
            intro: String(chapters.first?.body.prefix(120) ?? ""),
            coverData: nil,
            coverExtension: nil,
            chapters: chapters
        )
    }

    static func decodeText(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }

        // 1. UTF-8 BOM
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF,
           let s = String(data: data.subdata(in: 3..<data.count), encoding: .utf8) {
            return s
        }
        // 2. UTF-16 BOM
        if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)),
           let s = String(data: data, encoding: .utf16) {
            return s
        }
        // 3. Strict UTF-8
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        // 4. GB18030 (superset of GBK / GB2312)
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        if let s = String(data: data, encoding: gb18030) {
            return s
        }
        // 5. Big5
        let big5 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue))
        )
        if let s = String(data: data, encoding: big5) {
            return s
        }
        // 6. Fallback
        return String(decoding: data, as: UTF8.self)
    }

    static func splitTXTIntoChapters(_ text: String) -> [(title: String, body: String)] {
        let headingPattern = #"^(?:第[零〇一二两三四五六七八九十百千万亿0-9]{1,9}[章节回卷集部篇话](?:[\s：:、.—\-].*)?|Chapter\s+\d+(?:[\s：:.\-].*)?|(?:序[章言曲幕]?|楔子|引子|前言|后记|尾声|终章|番外(?:[\s：:].*)?))$"#
        let regex = try? NSRegularExpression(pattern: headingPattern, options: [.caseInsensitive])

        let lines = text.components(separatedBy: "\n")
        var headingIndices: [(lineIndex: Int, title: String)] = []

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60 else { continue }
            let ns = trimmed as NSString
            if let regex,
               regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) != nil {
                headingIndices.append((idx, trimmed))
            }
        }

        // If regex matched at least 2 chapter headings, split by headings
        if headingIndices.count >= 2 {
            var chapters: [(title: String, body: String)] = []
            chapters.reserveCapacity(headingIndices.count + 1)

            // Keep preface if substantial text precedes the first heading
            if headingIndices[0].lineIndex > 0 {
                let preface = normalizeParagraphs(lines[0..<headingIndices[0].lineIndex].joined(separator: "\n"))
                if preface.count >= 30 {
                    chapters.append(("序言", preface))
                }
            }

            for i in 0..<headingIndices.count {
                let startLine = headingIndices[i].lineIndex + 1
                let endLine = (i + 1 < headingIndices.count) ? headingIndices[i + 1].lineIndex : lines.count
                guard startLine <= endLine else { continue }
                let rawBody = lines[startLine..<endLine].joined(separator: "\n")
                let body = normalizeParagraphs(rawBody)
                if !body.isEmpty {
                    chapters.append((headingIndices[i].title, body))
                }
            }

            if !chapters.isEmpty {
                return chapters
            }
        }

        // Fallback: split into ~8,000-char chunks along paragraph boundaries
        return splitIntoChunks(normalizeParagraphs(text), maxCharsPerChunk: 8_000)
    }

    private static func splitIntoChunks(_ text: String, maxCharsPerChunk: Int) -> [(title: String, body: String)] {
        let paragraphs = text.components(separatedBy: "\n\n")
        var chunks: [(title: String, body: String)] = []
        var buffer: [String] = []
        var currentLen = 0

        for para in paragraphs {
            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if currentLen > 0 && currentLen + trimmed.count > maxCharsPerChunk {
                chunks.append(("第 \(chunks.count + 1) 节", buffer.joined(separator: "\n\n")))
                buffer.removeAll(keepingCapacity: true)
                currentLen = 0
            }
            buffer.append(trimmed)
            currentLen += trimmed.count + 2
        }
        if !buffer.isEmpty {
            chunks.append(("第 \(chunks.count + 1) 节", buffer.joined(separator: "\n\n")))
        }
        return chunks
    }

    private static func normalizeParagraphs(_ raw: String) -> String {
        let lines = raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - EPUB Parsing

    static func parseEPUB(data: Data, filename: String) throws -> ParsedLocalBook {
        let archive = try MinimalZipArchive(data: data)

        // 1. Locate OPF path from META-INF/container.xml (or first .opf entry)
        var opfPath: String?
        if let containerData = try archive.readData(named: "META-INF/container.xml") {
            opfPath = ContainerXMLParser.parseRootfilePath(from: containerData)
        }
        if opfPath == nil {
            opfPath = archive.entries.first { $0.path.lowercased().hasSuffix(".opf") }?.path
        }
        guard let opfPath,
              let opfData = try archive.readData(named: opfPath) else {
            throw LocalBookImportError.invalidEPUB("找不到 OPF 元数据文件")
        }

        let opfDir = parentDirectory(of: opfPath)
        let opf = OPFPackageParser.parse(data: opfData)

        let fallbackTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        let title = (opf.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? opf.title!.trimmingCharacters(in: .whitespacesAndNewlines)
            : (fallbackTitle.isEmpty ? "本地 EPUB" : fallbackTitle)
        let author = opf.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let intro = opf.bookDescription.map { raw in
            raw.contains("<") ? TextCleaner.extractParagraphsFromHTML(raw) : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2. Extract cover image if declared in manifest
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
            let fullCoverPath = resolveRelativePath(coverHref, relativeTo: opfDir)
            if let bytes = try? archive.readData(named: fullCoverPath), !bytes.isEmpty {
                coverData = bytes
                let ext = URL(fileURLWithPath: fullCoverPath).pathExtension.lowercased()
                coverExt = ext.isEmpty ? "jpg" : ext
            }
        }

        // 3. Parse NCX / EPUB3 Nav titles (href -> title)
        var hrefTitleMap: [String: String] = [:]

        // EPUB 2 NCX
        let ncxItem = opf.spineTocId.flatMap { opf.manifest[$0] }
            ?? opf.manifest.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" || $0.href.lowercased().hasSuffix(".ncx") })
        if let ncxItem {
            let ncxPath = resolveRelativePath(ncxItem.href, relativeTo: opfDir)
            if let ncxData = try? archive.readData(named: ncxPath) {
                let ncxDir = parentDirectory(of: ncxPath)
                for (src, label) in NCXParser.parse(data: ncxData) {
                    let cleanSrc = src.components(separatedBy: "#").first ?? src
                    let resolved = resolveRelativePath(cleanSrc, relativeTo: ncxDir).lowercased()
                    if hrefTitleMap[resolved] == nil {
                        hrefTitleMap[resolved] = label
                    }
                }
            }
        }

        // EPUB 3 Nav XHTML
        if let navItem = opf.manifest.values.first(where: { $0.properties?.contains("nav") == true }) {
            let navPath = resolveRelativePath(navItem.href, relativeTo: opfDir)
            if let navData = try? archive.readData(named: navPath) {
                let navDir = parentDirectory(of: navPath)
                let navHTML = decodeText(navData)
                for (href, label) in parseNavLinks(navHTML) {
                    let cleanHref = href.components(separatedBy: "#").first ?? href
                    let resolved = resolveRelativePath(cleanHref, relativeTo: navDir).lowercased()
                    if hrefTitleMap[resolved] == nil {
                        hrefTitleMap[resolved] = label
                    }
                }
            }
        }

        // 4. Walk spine items in reading order
        var chapters: [(title: String, body: String)] = []
        chapters.reserveCapacity(opf.spineIdRefs.count)

        for idref in opf.spineIdRefs {
            guard let item = opf.manifest[idref] else { continue }
            let fullPath = resolveRelativePath(item.href, relativeTo: opfDir)
            guard let itemData = try? archive.readData(named: fullPath), !itemData.isEmpty else { continue }

            let html = decodeText(itemData)
            let body = TextCleaner.extractParagraphsFromHTML(html)
            let cleanedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanedBody.count >= 20 else { continue }

            let chapterTitle = hrefTitleMap[fullPath.lowercased()]
                ?? extractHTMLHeading(from: html)
                ?? "第 \(chapters.count + 1) 章"
            chapters.append((chapterTitle, cleanedBody))
        }

        guard !chapters.isEmpty else {
            throw LocalBookImportError.invalidEPUB("未在书脊中找到有效章节正文")
        }

        return ParsedLocalBook(
            title: title,
            author: (author?.isEmpty == false) ? author : "本地 EPUB",
            intro: intro,
            coverData: coverData,
            coverExtension: coverExt,
            chapters: chapters
        )
    }

    // MARK: - Path & HTML Helpers

    private static func saveLocalCover(data: Data, bookId: String, fileExtension: String) -> String? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = appSupport.appendingPathComponent("NovelReader/LocalCovers", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("\(bookId).\(fileExtension)")
        do {
            try data.write(to: target, options: .atomic)
            return target.absoluteString
        } catch {
            return nil
        }
    }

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
                let plain = inner
                    .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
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
            let label = ns.substring(with: match.range(at: 2))
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !href.isEmpty && !label.isEmpty {
                out.append((href, label))
            }
        }
        return out
    }
}

// MARK: - Lightweight EPUB XML Parsers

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

    private var currentTag = ""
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
        currentTag = local
        currentText = ""

        switch local {
        case "meta":
            if attributeDict["name"]?.lowercased() == "cover",
               let content = attributeDict["content"], !content.isEmpty {
                coverItemId = content
            }
        case "item":
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                let mediaType = attributeDict["media-type"] ?? ""
                manifest[id] = ManifestItem(
                    id: id,
                    href: href,
                    mediaType: mediaType,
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
        currentTag = ""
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
