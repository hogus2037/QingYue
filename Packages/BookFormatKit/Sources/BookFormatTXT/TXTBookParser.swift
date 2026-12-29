import BookFormatCore
import Foundation

/// Pure-Swift TXT book parser supporting UTF-8/UTF-16/GB18030/Big5 auto-detection,
/// customizable Chinese/English chapter regex rules (Legado `txtTocRule` compatible), and safe paragraph chunking.
public struct TXTBookParser: BookFormatParser {
    public let format: BookFormatKind = .txt
    public let supportedExtensions: Set<String> = ["txt", "text", ""]

    public static let defaultChapterPatterns: [String] = [
        #"^(?:第[零〇一二两三四五六七八九十百千万亿0-9]{1,9}[章节回卷集部篇话](?:[\s：:、.—\-].*)?|Chapter\s+\d+(?:[\s：:.\-].*)?|(?:序[章言曲幕]?|楔子|引子|前言|后记|尾声|终章|番外(?:[\s：:].*)?))$"#
    ]

    public init() {}

    public func parse(
        data: Data,
        filename: String,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        let rawText = TextEncodingDetector.decode(data)
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BookFormatError.emptyContent
        }

        let baseTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = baseTitle.isEmpty ? "本地 TXT" : baseTitle

        let patterns = (options.txtChapterRulePatterns?.isEmpty == false)
            ? options.txtChapterRulePatterns!
            : Self.defaultChapterPatterns
        let chapters = Self.splitIntoChapters(
            rawText,
            patterns: patterns,
            fallbackChunkSize: options.txtFallbackChunkSize
        )

        return ParsedBookDocument(
            format: .txt,
            renderMode: .reflowable,
            title: title,
            author: "本地 TXT",
            intro: String(chapters.first?.plainText.prefix(120) ?? ""),
            coverData: nil,
            coverExtension: nil,
            pageCount: nil,
            chapters: chapters,
            resources: [:]
        )
    }

    public static func splitIntoChapters(
        _ text: String,
        patterns: [String] = defaultChapterPatterns,
        fallbackChunkSize: Int = 8_000
    ) -> [ParsedBookChapter] {
        let regexes = patterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
        let lines = text.components(separatedBy: "\n")
        var headings: [(lineIndex: Int, title: String)] = []

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60 else { continue }
            let range = NSRange(location: 0, length: (trimmed as NSString).length)
            if regexes.contains(where: { $0.firstMatch(in: trimmed, range: range) != nil }) {
                headings.append((idx, trimmed))
            }
        }

        if headings.count >= 2 {
            var chapters: [ParsedBookChapter] = []
            chapters.reserveCapacity(headings.count + 1)

            if headings[0].lineIndex > 0 {
                let preface = normalizeParagraphs(lines[0..<headings[0].lineIndex].joined(separator: "\n"))
                if preface.count >= 30 {
                    chapters.append(ParsedBookChapter(title: "序言", plainText: preface))
                }
            }

            for i in 0..<headings.count {
                let startLine = headings[i].lineIndex + 1
                let endLine = (i + 1 < headings.count) ? headings[i + 1].lineIndex : lines.count
                guard startLine <= endLine else { continue }
                let body = normalizeParagraphs(lines[startLine..<endLine].joined(separator: "\n"))
                if !body.isEmpty {
                    chapters.append(ParsedBookChapter(title: headings[i].title, plainText: body))
                }
            }

            if !chapters.isEmpty {
                return chapters
            }
        }

        return splitIntoChunks(normalizeParagraphs(text), maxCharsPerChunk: fallbackChunkSize)
    }

    private static func splitIntoChunks(_ text: String, maxCharsPerChunk: Int) -> [ParsedBookChapter] {
        let paragraphs = text.components(separatedBy: "\n\n")
        var chunks: [ParsedBookChapter] = []
        var buffer: [String] = []
        var currentLen = 0

        for para in paragraphs {
            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if currentLen > 0 && currentLen + trimmed.count > maxCharsPerChunk {
                chunks.append(ParsedBookChapter(title: "第 \(chunks.count + 1) 节", plainText: buffer.joined(separator: "\n\n")))
                buffer.removeAll(keepingCapacity: true)
                currentLen = 0
            }
            buffer.append(trimmed)
            currentLen += trimmed.count + 2
        }
        if !buffer.isEmpty {
            chunks.append(ParsedBookChapter(title: "第 \(chunks.count + 1) 节", plainText: buffer.joined(separator: "\n\n")))
        }
        return chunks
    }

    private static func normalizeParagraphs(_ raw: String) -> String {
        raw.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }
}
