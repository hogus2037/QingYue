import BookFormatKit
import Foundation

@main
struct EBookCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        do {
            switch command {
            case "inspect":
                guard let path = args.dropFirst().first else {
                    fputs("Usage: ebook-cli inspect <file.(txt|epub|pdf|cbz)>\n", stderr)
                    exit(2)
                }
                let url = URL(fileURLWithPath: path)
                let doc = try BookFormatRegistry.shared.parse(fileURL: url)
                print("=== BookFormatKit Inspection ===")
                print("File:       \(url.lastPathComponent)")
                print("Format:     \(doc.format.rawValue.uppercased()) (\(doc.renderMode.rawValue))")
                print("Title:      \(doc.title)")
                print("Author:     \(doc.author ?? "-")")
                if let pages = doc.pageCount {
                    print("Pages:      \(pages)")
                } else {
                    print("Chapters:   \(doc.chapters.count)")
                }
                print("Cover:      \(doc.coverData.map { "\($0.count) bytes (.\(doc.coverExtension ?? "img"))" } ?? "none")")
                print("Resources:  \(doc.resources.count)")
                if !doc.chapters.isEmpty {
                    print("\nFirst Chapters:")
                    for (idx, ch) in doc.chapters.prefix(10).enumerated() {
                        print("  [\(idx + 1)] \(ch.title) (\(ch.plainText.count) chars, \(ch.blocks.count) blocks)")
                    }
                    if let firstPreview = doc.chapters.first?.plainText.prefix(160) {
                        print("\nPreview:\n  \(firstPreview.replacingOccurrences(of: "\n", with: " "))…")
                    }
                }
            case "--help", "-h", "help":
                printUsage()
            default:
                fputs("Unknown command: \(command)\n", stderr)
                printUsage()
                exit(2)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        ebook-cli — BookFormatKit command-line e-book parser & inspector

        USAGE:
          ebook-cli inspect <file.(txt|epub|pdf)>
        """)
    }
}
