import SwiftUI
import UIKit

/// Shared book cover component used by the bookshelf and the search results.
///
/// Two jobs beyond "show the picture":
/// 1. Skip / reject the generic "暂无封面" assets that book sources serve — they are blank
///    white cards that glare in dark mode and make a shelf look broken.
/// 2. Fall back to a deterministic typographic cover so every book still has a distinct face.
struct BookCoverThumbnail: View {
    let title: String
    let coverUrl: String?
    let referer: String?
    var author: String? = nil
    var cornerRadius: CGFloat = 6

    @State private var uiImage: UIImage?

    var body: some View {
        Color.clear
            .overlay {
                if let uiImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    GeneratedBookCover(title: title, author: author)
                }
            }
            .overlay {
                // Thin top sheen so covers sit slightly "above" the background.
                LinearGradient(
                    colors: [Color.white.opacity(0.10), .clear],
                    startPoint: .top,
                    endPoint: .center
                )
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
            .task(id: coverUrl) {
                guard let coverUrl, !coverUrl.isEmpty,
                      !CoverImageCache.looksLikePlaceholderURL(coverUrl) else {
                    uiImage = nil
                    return
                }
                if let sync = CoverImageCache.shared.cachedImageSync(for: coverUrl) {
                    uiImage = CoverImageCache.shared.isPlaceholderImage(sync, key: coverUrl) ? nil : sync
                    return
                }
                let loaded = await CoverImageCache.shared.loadImage(urlString: coverUrl, referer: referer)
                if let loaded, !CoverImageCache.shared.isPlaceholderImage(loaded, key: coverUrl) {
                    uiImage = loaded
                } else {
                    uiImage = nil
                }
            }
    }
}

/// Typographic fallback cover: a muted palette picked from the title plus the title itself.
/// The palette is stable per book, so the shelf looks intentional instead of random.
struct GeneratedBookCover: View {
    let title: String
    var author: String? = nil

    private static let palettes: [(Color, Color)] = [
        (Color(red: 0.24, green: 0.36, blue: 0.46), Color(red: 0.16, green: 0.26, blue: 0.34)),
        (Color(red: 0.55, green: 0.29, blue: 0.25), Color(red: 0.43, green: 0.22, blue: 0.19)),
        (Color(red: 0.29, green: 0.42, blue: 0.34), Color(red: 0.21, green: 0.31, blue: 0.25)),
        (Color(red: 0.36, green: 0.33, blue: 0.44), Color(red: 0.27, green: 0.24, blue: 0.34)),
        (Color(red: 0.54, green: 0.45, blue: 0.33), Color(red: 0.42, green: 0.35, blue: 0.26)),
        (Color(red: 0.31, green: 0.43, blue: 0.48), Color(red: 0.23, green: 0.32, blue: 0.36))
    ]

    private var palette: (Color, Color) {
        let seed = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        return Self.palettes[seed % Self.palettes.count]
    }

    var body: some View {
        GeometryReader { geo in
            let fontSize = max(10, geo.size.width * 0.2)
            ZStack {
                LinearGradient(
                    colors: [palette.0, palette.1],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                // Book spine hint
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(Color.white.opacity(0.10))
                        .frame(width: max(2, geo.size.width * 0.05))
                    Spacer()
                }

                Text(String(title.prefix(12)))
                    .font(.system(size: fontSize, weight: .semibold, design: .serif))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.75)
                    .padding(.horizontal, geo.size.width * 0.12)

                // Author in small caps at the foot, only when there is room.
                if let author, !author.isEmpty, geo.size.height > 60 {
                    Text(author)
                        .font(.system(size: max(8, geo.size.width * 0.11)))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, geo.size.height * 0.08)
                }
            }
        }
    }
}
