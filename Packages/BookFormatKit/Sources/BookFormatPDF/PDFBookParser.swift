import BookFormatCore
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Cross-platform (iOS + macOS) Apple `PDFKit` parser extracting metadata, page count,
/// and first-page JPEG cover thumbnail without depending on UIKit/AppKit.
public struct PDFBookParser: BookFormatParser {
    public let format: BookFormatKind = .pdf
    public let supportedExtensions: Set<String> = ["pdf"]

    public init() {}

    public func canParse(data: Data, filename: String) -> Bool {
        if URL(fileURLWithPath: filename).pathExtension.lowercased() == "pdf" {
            return true
        }
        // Check "%PDF-" header magic
        return data.count >= 5
            && data[0] == 0x25 && data[1] == 0x50 && data[2] == 0x44 && data[3] == 0x46 && data[4] == 0x2D
    }

    public func parse(
        data: Data,
        filename: String,
        options: BookFormatParseOptions = .default
    ) throws -> ParsedBookDocument {
        guard let document = PDFDocument(data: data) else {
            throw BookFormatError.invalidDocument(format: .pdf, reason: "无法打开该 PDF 文件或文件已损坏")
        }
        if document.isLocked && !document.unlock(withPassword: "") {
            throw BookFormatError.invalidDocument(format: .pdf, reason: "该 PDF 已加密，暂不支持受密码保护的文件")
        }
        let pageCount = document.pageCount
        guard pageCount > 0 else {
            throw BookFormatError.invalidDocument(format: .pdf, reason: "PDF 页数为 0")
        }

        let attrs = document.documentAttributes ?? [:]
        let metaTitle = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (metaTitle?.isEmpty == false) ? metaTitle! : (fallbackTitle.isEmpty ? "本地 PDF" : fallbackTitle)

        let metaAuthor = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let author = (metaAuthor?.isEmpty == false) ? metaAuthor! : "本地 PDF"

        let coverData = document.page(at: 0).flatMap { Self.renderThumbnailJPEG(page: $0, maxSize: CGSize(width: 480, height: 660)) }

        return ParsedBookDocument(
            format: .pdf,
            renderMode: .fixedPage,
            title: title,
            author: author,
            intro: "本地 PDF 文档（共 \(pageCount) 页）",
            coverData: coverData,
            coverExtension: coverData != nil ? "jpg" : nil,
            pageCount: pageCount,
            chapters: [],
            resources: [:]
        )
    }

    private static func renderThumbnailJPEG(page: PDFPage, maxSize: CGSize) -> Data? {
        let bounds = page.bounds(for: .cropBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(maxSize.width / bounds.width, maxSize.height / bounds.height)
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .cropBox, to: ctx)

        guard let cgImage = ctx.makeImage() else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }

        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }
}
