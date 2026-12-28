import Foundation
import CoreText
import UIKit

enum PaginationEngine {
    static func buildAttributedString(
        title: String,
        body: String,
        config: TypographyConfig
    ) -> NSAttributedString {
        let displayTitle = config.enableT2S ? TextCleaner.convertTraditionalToSimplified(title) : title
        let displayBody = config.enableT2S ? TextCleaner.convertTraditionalToSimplified(body) : body

        let result = NSMutableAttributedString()

        // Chapter Title
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.lineSpacing = max(6, config.lineSpacing * 0.6)
        titleStyle.paragraphSpacing = config.paragraphSpacing + 12
        titleStyle.alignment = .left

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: config.fontFamily.uiFont(size: config.fontSize + 5, bold: true),
            .foregroundColor: config.theme.uiTextColor,
            .paragraphStyle: titleStyle
        ]
        let trimmedTitle = displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            result.append(NSAttributedString(string: trimmedTitle + "\n", attributes: titleAttrs))
        }

        // Body Paragraphs
        let bodyStyle = NSMutableParagraphStyle()
        bodyStyle.lineSpacing = config.lineSpacing
        bodyStyle.paragraphSpacing = config.paragraphSpacing
        bodyStyle.firstLineHeadIndent = config.fontSize * CGFloat(config.firstLineIndentChars)
        bodyStyle.alignment = .justified
        bodyStyle.lineBreakMode = .byWordWrapping

        let bodyAttrs: [NSAttributedString.Key: Any] = [
            .font: config.fontFamily.uiFont(size: config.fontSize, bold: false),
            .foregroundColor: config.theme.uiTextColor,
            .paragraphStyle: bodyStyle
        ]

        let rawLines = displayBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if rawLines.isEmpty {
            result.append(NSAttributedString(string: "（本章暂无正文内容）", attributes: bodyAttrs))
        } else {
            let joined = rawLines.joined(separator: "\n")
            result.append(NSAttributedString(string: joined, attributes: bodyAttrs))
        }

        return result
    }

    static func contentRect(
        for viewportSize: CGSize,
        safeTop: CGFloat = 0,
        safeBottom: CGFloat = 0,
        config: TypographyConfig
    ) -> CGRect {
        let effectiveTop = max(28, config.topMargin + safeTop)
        let effectiveBottom = max(24, config.bottomMargin + safeBottom)
        let width = max(80, viewportSize.width - config.horizontalMargin * 2)
        let height = max(120, viewportSize.height - effectiveTop - effectiveBottom)
        return CGRect(x: config.horizontalMargin, y: effectiveTop, width: width, height: height)
    }

    static func paginate(
        chapterId: String,
        title: String,
        body: String,
        viewportSize: CGSize,
        safeTop: CGFloat = 0,
        safeBottom: CGFloat = 0,
        config: TypographyConfig
    ) -> ChapterLayout {
        let attributed = buildAttributedString(title: title, body: body, config: config)
        let rect = contentRect(for: viewportSize, safeTop: safeTop, safeBottom: safeBottom, config: config)
        let slices = paginate(attributedText: attributed, frameSize: rect.size)
        return ChapterLayout(
            chapterId: chapterId,
            chapterTitle: config.enableT2S ? TextCleaner.convertTraditionalToSimplified(title) : title,
            attributedText: attributed,
            pages: slices,
            contentRect: rect,
            viewportSize: viewportSize
        )
    }

    static func paginate(attributedText: NSAttributedString, frameSize: CGSize) -> [PageSlice] {
        let totalLength = attributedText.length
        guard totalLength > 0 else {
            return [PageSlice(pageIndex: 0, range: NSRange(location: 0, length: 0))]
        }

        let safeWidth = max(60, frameSize.width)
        let safeHeight = max(80, frameSize.height)
        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: safeWidth, height: safeHeight), transform: nil)

        var slices: [PageSlice] = []
        var location = 0
        var pageIndex = 0

        while location < totalLength {
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(location, 0), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)

            let length: Int
            if visible.length > 0 {
                length = visible.length
            } else {
                // Defensive guard against extreme viewport constraints
                length = min(1, totalLength - location)
            }

            slices.append(PageSlice(pageIndex: pageIndex, range: NSRange(location: location, length: length), ctFrame: frame))
            location += length
            pageIndex += 1
        }

        return slices
    }
}
