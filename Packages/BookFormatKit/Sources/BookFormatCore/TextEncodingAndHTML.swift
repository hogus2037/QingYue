import Foundation

/// Auto-detects UTF-8 (with/without BOM), UTF-16, GB18030 (GBK/GB2312), and Big5 text encodings.
public enum TextEncodingDetector {

    public static func decode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }

        // 1. UTF-8 BOM
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF,
           let s = String(data: data.subdata(in: 3..<data.count), encoding: .utf8) {
            return s
        }
        // 2. UTF-16 BOM (LE / BE)
        if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)),
           let s = String(data: data, encoding: .utf16) {
            return s
        }
        // 3. Strict UTF-8
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        // 4. GB18030 (superset of GBK & GB2312)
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
        // 6. Lossy UTF-8 fallback
        return String(decoding: data, as: UTF8.self)
    }
}

/// Pure-Swift XHTML/HTML block extractor preserving headings, paragraphs, blockquotes, and inline images.
public enum HTMLBlockExtractor {

    public static func extractBlocks(
        fromHTML html: String,
        resolveImagePath: ((String) -> String)? = nil
    ) -> [BookContentBlock] {
        var working = html
        // Focus on <body> if present so <head>/<title>/<style> never pollute chapter content
        if let bodyRegex = try? NSRegularExpression(pattern: #"<body[^>]*>([\s\S]*?)</body>"#, options: [.caseInsensitive]),
           let match = bodyRegex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)) {
            working = (working as NSString).substring(with: match.range(at: 1))
        }

        // Remove scripts, styles, comments
        working = working
            .replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?is)<(script|style|noscript|svg)[^>]*>[\s\S]*?</\1>"#, with: "", options: .regularExpression)

        // Replace <img> tags with an internal marker token so images keep exact reading order
        let imgMarkerPrefix = "\u{001E}IMG::"
        let imgMarkerSuffix = "\u{001F}"
        if let imgRegex = try? NSRegularExpression(
            pattern: #"<img\b[^>]*\bsrc\s*=\s*["']([^"']+)["'][^>]*>"#,
            options: [.caseInsensitive]
        ) {
            let ns = working as NSString
            let matches = imgRegex.matches(in: working, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let src = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = resolveImagePath?(src) ?? src
                let tagText = ns.substring(with: m.range)
                let alt = extractAttribute("alt", fromTag: tagText) ?? ""
                let token = "\n\(imgMarkerPrefix)\(resolved)\t\(alt)\(imgMarkerSuffix)\n"
                if let range = Range(m.range, in: working) {
                    working.replaceSubrange(range, with: token)
                }
            }
        }

        // Mark headings & blockquotes before general tag stripping
        let headMarkerPrefix = "\u{001E}H"
        let quoteMarkerPrefix = "\u{001E}Q::"
        for level in 1...4 {
            if let hRegex = try? NSRegularExpression(pattern: #"(?is)<h\#(level)[^>]*>([\s\S]*?)</h\#(level)>"#) {
                let ns = working as NSString
                for m in hRegex.matches(in: working, range: NSRange(location: 0, length: ns.length)).reversed() {
                    let inner = stripTagsAndDecode(ns.substring(with: m.range(at: 1)))
                    if let range = Range(m.range, in: working) {
                        working.replaceSubrange(range, with: "\n\(headMarkerPrefix)\(level)::\(inner)\n")
                    }
                }
            }
        }
        if let qRegex = try? NSRegularExpression(pattern: #"(?is)<blockquote[^>]*>([\s\S]*?)</blockquote>"#) {
            let ns = working as NSString
            for m in qRegex.matches(in: working, range: NSRange(location: 0, length: ns.length)).reversed() {
                let inner = stripTagsAndDecode(ns.substring(with: m.range(at: 1)))
                if let range = Range(m.range, in: working) {
                    working.replaceSubrange(range, with: "\n\(quoteMarkerPrefix)\(inner)\n")
                }
            }
        }

        // Convert remaining block boundaries & <br> to newlines
        working = working
            .replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)</(p|div|li|tr|section|article|header|footer|dd|dt)>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<(p|div|li|tr|section|article)[^>]*>"#, with: "\n", options: .regularExpression)

        // Strip remaining tags & decode HTML entities
        working = stripTagsAndDecode(working)

        var blocks: [BookContentBlock] = []
        for rawLine in working.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            if line.hasPrefix(imgMarkerPrefix), line.hasSuffix(imgMarkerSuffix) {
                let inner = String(line.dropFirst(imgMarkerPrefix.count).dropLast(imgMarkerSuffix.count))
                let parts = inner.components(separatedBy: "\t")
                let path = parts.first ?? ""
                let caption = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
                if !path.isEmpty {
                    blocks.append(.image(resourcePath: path, caption: caption))
                }
            } else if line.hasPrefix(headMarkerPrefix),
                      let sep = line.range(of: "::") {
                let levelStr = String(line[line.index(line.startIndex, offsetBy: headMarkerPrefix.count)..<sep.lowerBound])
                let text = String(line[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    blocks.append(.heading(level: Int(levelStr) ?? 1, text: text))
                }
            } else if line.hasPrefix(quoteMarkerPrefix) {
                let text = String(line.dropFirst(quoteMarkerPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    blocks.append(.quote(text))
                }
            } else {
                blocks.append(.paragraph(line))
            }
        }
        return blocks
    }

    public static func stripTagsAndDecode(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return decodeHTMLEntities(stripped)
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    public static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        let named: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&hellip;", "…"),
            ("&ldquo;", "“"),
            ("&rdquo;", "”"),
            ("&lsquo;", "‘"),
            ("&rsquo;", "’")
        ]
        for (entity, replacement) in named where out.contains(entity) {
            out = out.replacingOccurrences(of: entity, with: replacement)
        }
        // Numeric entities &#1234; and &#x1F600;
        if out.contains("&#"),
           let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) {
            let ns = out as NSString
            for match in regex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                let token = ns.substring(with: match.range(at: 1))
                let code: UInt32?
                if token.hasPrefix("x") || token.hasPrefix("X") {
                    code = UInt32(token.dropFirst(), radix: 16)
                } else {
                    code = UInt32(token, radix: 10)
                }
                if let code, let scalar = UnicodeScalar(code), let range = Range(match.range, in: out) {
                    out.replaceSubrange(range, with: String(scalar))
                }
            }
        }
        return out
    }

    private static func extractAttribute(_ name: String, fromTag tag: String) -> String? {
        let pattern = #"\b\#(name)\s*=\s*["']([^"']*)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) else {
            return nil
        }
        return decodeHTMLEntities((tag as NSString).substring(with: match.range(at: 1)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
