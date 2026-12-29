@_exported import BookFormatCBZ
@_exported import BookFormatCore
@_exported import BookFormatEPUB
@_exported import BookFormatPDF
@_exported import BookFormatTXT
import Foundation

/// Central registry dispatching local book files/data to registered `BookFormatParser` plugins.
public final class BookFormatRegistry: @unchecked Sendable {
    public static let shared = BookFormatRegistry()

    private var parsers: [any BookFormatParser]
    private let lock = NSLock()

    public init(parsers: [any BookFormatParser] = [
        EPUBBookParser(),
        PDFBookParser(),
        CBZBookParser(),
        TXTBookParser()
    ]) {
        self.parsers = parsers
    }

    public func register(_ parser: any BookFormatParser) {
        lock.withLock {
            parsers.removeAll { $0.format == parser.format }
            parsers.insert(parser, at: 0)
        }
    }

    public var registeredFormats: [BookFormatKind] {
        lock.withLock { parsers.map(\.format) }
    }

    public func parser(for data: Data, filename: String) -> (any BookFormatParser)? {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        let snapshot = lock.withLock { parsers }
        // Prefer exact file-extension match first, then magic-byte sniff
        if !ext.isEmpty, let exact = snapshot.first(where: { $0.supportedExtensions.contains(ext) }) {
            return exact
        }
        if let sniffed = snapshot.first(where: { $0.canParse(data: data, filename: filename) }) {
            return sniffed
        }
        if ext.isEmpty {
            return snapshot.first(where: { $0.format == .txt })
        }
        return nil
    }

    public func parse(
        data: Data,
        filename: String,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        guard let parser = parser(for: data, filename: filename) else {
            let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
            throw BookFormatError.unsupportedFormat(ext)
        }
        return try parser.parse(data: data, filename: filename, options: options)
    }

    public func parse(
        fileURL: URL,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        let data = try Data(contentsOf: fileURL)
        return try parse(data: data, filename: fileURL.lastPathComponent, options: options)
    }
}
