# BookFormatKit

Zero-third-party-dependency multi-format e-book parsing package for Apple platforms (`iOS 17+`, `macOS 14+`), hosted inside QingYue under `Packages/BookFormatKit`.

## Products

| Product | Responsibility |
| :--- | :--- |
| **`BookFormatCore`** | `BookFormatParser` protocol, `ParsedBookDocument`, `BookContentBlock` (headings, paragraphs, quotes, inline images), `TextEncodingDetector`, `HTMLBlockExtractor`. |
| **`BookFormatTXT`** | Auto-encoding detection (UTF-8 / UTF-16 / GB18030 / Big5), customizable chapter regex splitting, and paragraph-boundary chunking. |
| **`BookFormatEPUB`** | Pure-Swift `MinimalZipArchive` (`Compression` framework), OPF/NCX/EPUB3 Nav parsing, cover + inline image extraction. |
| **`BookFormatPDF`** | Cross-platform `PDFKit` + `ImageIO` metadata, page count, and first-page JPEG thumbnail extraction (no UIKit/AppKit dependency). |
| **`BookFormatCBZ`** | Zero-dep CBZ comic archive parser (`ComicInfo.xml`, natural numeric page sorting, lazy on-demand `CBZArchiveReader`). |
| **`BookFormatKit`** | Umbrella library re-exporting all modules + `BookFormatRegistry`. |
| **`ebook-cli`** | Command-line inspector: `swift run --package-path Packages/BookFormatKit ebook-cli inspect <book.(txt|epub|pdf|cbz)>`. |

## Testing

```bash
swift test --package-path Packages/BookFormatKit
```
