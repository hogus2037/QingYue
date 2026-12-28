import Foundation
import SwiftUI
import UIKit

enum ReaderTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case pureWhite
    case warmPaper
    case kraftPaper
    case eyeCareGreen
    case oledDark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pureWhite: return "素白"
        case .warmPaper: return "暖纸"
        case .kraftPaper: return "牛皮"
        case .eyeCareGreen: return "护眼"
        case .oledDark: return "夜间"
        }
    }

    var isDark: Bool {
        self == .oledDark
    }

    var uiBackgroundColor: UIColor {
        switch self {
        case .pureWhite: return UIColor(red: 0.992, green: 0.992, blue: 0.992, alpha: 1)
        case .warmPaper: return UIColor(red: 0.961, green: 0.937, blue: 0.894, alpha: 1) // #F5EFE4 Qidian warm paper
        case .kraftPaper: return UIColor(red: 0.914, green: 0.867, blue: 0.776, alpha: 1) // #E9DDC6
        case .eyeCareGreen: return UIColor(red: 0.855, green: 0.906, blue: 0.843, alpha: 1) // #DAE7D7
        case .oledDark: return UIColor(red: 0.098, green: 0.098, blue: 0.106, alpha: 1) // #19191B
        }
    }

    var uiTextColor: UIColor {
        switch self {
        case .pureWhite: return UIColor(red: 0.145, green: 0.145, blue: 0.153, alpha: 1)
        case .warmPaper: return UIColor(red: 0.153, green: 0.141, blue: 0.129, alpha: 1) // #272421
        case .kraftPaper: return UIColor(red: 0.196, green: 0.157, blue: 0.118, alpha: 1)
        case .eyeCareGreen: return UIColor(red: 0.129, green: 0.204, blue: 0.149, alpha: 1)
        case .oledDark: return UIColor(red: 0.725, green: 0.725, blue: 0.745, alpha: 1)
        }
    }

    var uiSecondaryTextColor: UIColor {
        switch self {
        case .oledDark: return UIColor(white: 0.48, alpha: 1)
        default: return UIColor(red: 0.54, green: 0.51, blue: 0.47, alpha: 1)
        }
    }

    /// Qidian-style HUD surface color (clean light warm card in day mode, elevated charcoal in night mode).
    var hudSurfaceColor: Color {
        switch self {
        case .oledDark:
            return Color(red: 0.137, green: 0.137, blue: 0.149)
        case .pureWhite:
            return Color(red: 0.995, green: 0.995, blue: 0.995)
        case .eyeCareGreen:
            return Color(red: 0.922, green: 0.953, blue: 0.914)
        case .warmPaper, .kraftPaper:
            return Color(red: 0.988, green: 0.976, blue: 0.953) // #FCF9F3 Qidian HUD card
        }
    }

    var hudPillBackground: Color {
        isDark
            ? Color.white.opacity(0.09)
            : Color(red: 0.929, green: 0.910, blue: 0.878) // #EDE8E0
    }

    var hudTrackBackground: Color {
        isDark
            ? Color.white.opacity(0.14)
            : Color(red: 0.902, green: 0.882, blue: 0.851) // #E6E1D9
    }

    var hudAccentColor: Color {
        Color(red: 0.84, green: 0.24, blue: 0.22) // Qidian signature vermilion accent
    }

    var hudPrimaryTextColor: Color {
        isDark ? Color(white: 0.86) : Color(red: 0.20, green: 0.19, blue: 0.18)
    }

    var hudSecondaryTextColor: Color {
        isDark ? Color(white: 0.56) : Color(red: 0.46, green: 0.44, blue: 0.41)
    }

    var backgroundColor: Color { Color(uiColor: uiBackgroundColor) }
    var textColor: Color { Color(uiColor: uiTextColor) }
    var secondaryTextColor: Color { Color(uiColor: uiSecondaryTextColor) }
}

enum PageTurnStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case slide
    case curl
    case scroll

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .slide: return "左右平移"
        case .curl: return "仿真翻页"
        case .scroll: return "上下滚动"
        }
    }
}

enum ReaderFontFamily: String, CaseIterable, Codable, Identifiable, Sendable {
    case system
    case pingfang
    case songti
    case kaiti

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .system: return "系统"
        case .pingfang: return "苹方"
        case .songti: return "宋体"
        case .kaiti: return "楷体"
        }
    }

    func uiFont(size: CGFloat, bold: Bool = false) -> UIFont {
        switch self {
        case .system:
            return bold ? .systemFont(ofSize: size, weight: .semibold) : .systemFont(ofSize: size, weight: .regular)
        case .pingfang:
            let name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
            return UIFont(name: name, size: size) ?? .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        case .songti:
            let name = bold ? "STSongti-SC-Bold" : "STSongti-SC-Regular"
            return UIFont(name: name, size: size) ?? UIFont(name: "Songti SC", size: size) ?? .systemFont(ofSize: size)
        case .kaiti:
            let name = bold ? "STKaitiSC-Bold" : "STKaitiSC-Regular"
            return UIFont(name: name, size: size) ?? UIFont(name: "Kaiti SC", size: size) ?? .systemFont(ofSize: size)
        }
    }
}

struct TypographyConfig: Codable, Equatable, Sendable {
    var fontFamily: ReaderFontFamily = .pingfang
    var fontSize: CGFloat = 19
    var lineSpacing: CGFloat = 11
    var paragraphSpacing: CGFloat = 15
    var firstLineIndentChars: Int = 2
    var horizontalMargin: CGFloat = 20
    var topMargin: CGFloat = 30
    var bottomMargin: CGFloat = 28
    var theme: ReaderTheme = .warmPaper
    var pageTurnStyle: PageTurnStyle = .slide
    var enableT2S: Bool = true
    var autoPageIntervalSeconds: Double = 8
    var keepScreenAwake: Bool = false

    enum CodingKeys: String, CodingKey {
        case fontFamily, fontSize, lineSpacing, paragraphSpacing, firstLineIndentChars
        case horizontalMargin, topMargin, bottomMargin, theme, pageTurnStyle, enableT2S, autoPageIntervalSeconds, keepScreenAwake
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontFamily = try c.decodeIfPresent(ReaderFontFamily.self, forKey: .fontFamily) ?? .pingfang
        fontSize = try c.decodeIfPresent(CGFloat.self, forKey: .fontSize) ?? 19
        lineSpacing = try c.decodeIfPresent(CGFloat.self, forKey: .lineSpacing) ?? 11
        paragraphSpacing = try c.decodeIfPresent(CGFloat.self, forKey: .paragraphSpacing) ?? 15
        firstLineIndentChars = try c.decodeIfPresent(Int.self, forKey: .firstLineIndentChars) ?? 2
        horizontalMargin = try c.decodeIfPresent(CGFloat.self, forKey: .horizontalMargin) ?? 20
        topMargin = try c.decodeIfPresent(CGFloat.self, forKey: .topMargin) ?? 30
        bottomMargin = try c.decodeIfPresent(CGFloat.self, forKey: .bottomMargin) ?? 28
        theme = try c.decodeIfPresent(ReaderTheme.self, forKey: .theme) ?? .warmPaper
        pageTurnStyle = try c.decodeIfPresent(PageTurnStyle.self, forKey: .pageTurnStyle) ?? .slide
        enableT2S = try c.decodeIfPresent(Bool.self, forKey: .enableT2S) ?? true
        autoPageIntervalSeconds = try c.decodeIfPresent(Double.self, forKey: .autoPageIntervalSeconds) ?? 8
        keepScreenAwake = try c.decodeIfPresent(Bool.self, forKey: .keepScreenAwake) ?? false
    }

    private static let storageKey = "novel_reader.typography_config.v1"

    static func load() -> TypographyConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(TypographyConfig.self, from: data) else {
            return TypographyConfig()
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
        NotificationCenter.default.post(name: .typographyConfigDidChange, object: nil)
    }
}

extension Notification.Name {
    /// Posted whenever the reader typography/theme config is persisted, so app-wide
    /// appearance (which mirrors the reader background) can re-sync live.
    static let typographyConfigDidChange = Notification.Name("novel_reader.typography_config_did_change")
}
