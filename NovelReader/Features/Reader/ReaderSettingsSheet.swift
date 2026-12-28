import SwiftUI

/// Qidian-style inline bottom typography & reading panel (sits over the lower half so live page text remains visible above).
struct ReaderSettingsSheet: View {
    @Binding var config: TypographyConfig
    let onUpdate: ((inout TypographyConfig) -> Void) -> Void
    let onDismiss: () -> Void

    private var theme: ReaderTheme { config.theme }

    var body: some View {
        VStack(spacing: 16) {
            // Font size row: A-  [19]  A+  + Font family capsule
            HStack(spacing: 10) {
                Text("字号")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                Button {
                    onUpdate { $0.fontSize = max(14, $0.fontSize - 1) }
                } label: {
                    Text("A-")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(theme.hudPillBackground, in: Capsule())
                }

                Text("\(Int(config.fontSize))")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(theme.hudPrimaryTextColor)
                    .frame(width: 30)

                Button {
                    onUpdate { $0.fontSize = min(30, $0.fontSize + 1) }
                } label: {
                    Text("A+")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(theme.hudPillBackground, in: Capsule())
                }
            }

            // Font family row
            HStack(spacing: 10) {
                Text("字体")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                HStack(spacing: 8) {
                    ForEach(ReaderFontFamily.allCases) { family in
                        let selected = config.fontFamily == family
                        Button {
                            onUpdate { $0.fontFamily = family }
                        } label: {
                            Text(family.displayName)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(theme.hudPillBackground, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(selected ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                                )
                        }
                    }
                }
            }

            // Appearance mode: follow system dark/light, or pick a manual theme
            HStack(spacing: 10) {
                Text("外观")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                HStack(spacing: 8) {
                    Button {
                        onUpdate { $0.themeFollowsSystem = true }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "circle.lefthalf.filled")
                                .font(.caption2)
                            Text("跟随系统")
                        }
                        .font(.caption.weight(config.themeFollowsSystem ? .semibold : .regular))
                        .foregroundStyle(config.themeFollowsSystem ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(theme.hudPillBackground, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(config.themeFollowsSystem ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                        )
                    }

                    Button {
                        onUpdate { $0.themeFollowsSystem = false }
                    } label: {
                        Text("手动")
                            .font(.caption.weight(!config.themeFollowsSystem ? .semibold : .regular))
                            .foregroundStyle(!config.themeFollowsSystem ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(theme.hudPillBackground, in: Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(!config.themeFollowsSystem ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                            )
                    }
                }
            }

            if !config.themeFollowsSystem {
            // Theme swatches row (Qidian rounded pills)
            HStack(spacing: 10) {
                Text("背景")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                HStack(spacing: 10) {
                    ForEach(ReaderTheme.allCases) { t in
                        let selected = config.theme == t
                        Button {
                            onUpdate { $0.theme = t }
                        } label: {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(t.backgroundColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .overlay(
                                    Text(t.displayName)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(t.textColor)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(
                                            selected ? theme.hudAccentColor : Color.black.opacity(t.isDark ? 0.25 : 0.12),
                                            lineWidth: selected ? 1.8 : 0.8
                                        )
                                )
                        }
                    }
                }
            }
            }

            // Line spacing presets row
            HStack(spacing: 10) {
                Text("间距")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                let presets: [(label: String, line: CGFloat, para: CGFloat)] = [
                    ("紧凑", 7, 10),
                    ("适中", 11, 15),
                    ("宽松", 16, 20),
                    ("舒朗", 20, 24)
                ]
                HStack(spacing: 8) {
                    ForEach(presets, id: \.label) { preset in
                        let selected = abs(config.lineSpacing - preset.line) < 2
                        Button {
                            onUpdate {
                                $0.lineSpacing = preset.line
                                $0.paragraphSpacing = preset.para
                            }
                        } label: {
                            Text(preset.label)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(theme.hudPillBackground, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(selected ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                                )
                        }
                    }
                }
            }

            // Page turn style row
            HStack(spacing: 10) {
                Text("翻页")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                HStack(spacing: 8) {
                    ForEach(PageTurnStyle.allCases) { style in
                        let selected = config.pageTurnStyle == style
                        Button {
                            onUpdate { $0.pageTurnStyle = style }
                        } label: {
                            Text(style.displayName)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(theme.hudPillBackground, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(selected ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                                )
                        }
                    }
                }
            }

            // Auto-page speed & T2S row
            HStack(spacing: 10) {
                Text("自动")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                let intervals: [Double] = [5, 8, 12, 20]
                HStack(spacing: 6) {
                    ForEach(intervals, id: \.self) { sec in
                        let selected = Int(config.autoPageIntervalSeconds) == Int(sec)
                        Button {
                            onUpdate { $0.autoPageIntervalSeconds = sec }
                        } label: {
                            Text("\(Int(sec))秒")
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 30)
                                .background(theme.hudPillBackground, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(selected ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                                )
                        }
                    }
                }

                Button {
                    onUpdate { $0.enableT2S.toggle() }
                } label: {
                    Text(config.enableT2S ? "简" : "繁")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(config.enableT2S ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                        .frame(width: 44, height: 30)
                        .background(theme.hudPillBackground, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(config.enableT2S ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                        )
                }
            }

            // Keep screen awake row
            HStack(spacing: 10) {
                Text("屏幕")
                    .font(.subheadline)
                    .foregroundStyle(theme.hudSecondaryTextColor)
                    .frame(width: 36, alignment: .leading)

                HStack(spacing: 8) {
                    Button {
                        onUpdate { $0.keepScreenAwake = false }
                    } label: {
                        Text("跟随系统熄屏")
                            .font(.caption.weight(!config.keepScreenAwake ? .semibold : .regular))
                            .foregroundStyle(!config.keepScreenAwake ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(theme.hudPillBackground, in: Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(!config.keepScreenAwake ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                            )
                    }

                    Button {
                        onUpdate { $0.keepScreenAwake = true }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sun.max.fill")
                                .font(.caption2)
                            Text("保持屏幕常亮")
                        }
                        .font(.caption.weight(config.keepScreenAwake ? .semibold : .regular))
                        .foregroundStyle(config.keepScreenAwake ? theme.hudAccentColor : theme.hudPrimaryTextColor)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(theme.hudPillBackground, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(config.keepScreenAwake ? theme.hudAccentColor : .clear, lineWidth: 1.2)
                        )
                    }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: config)
        .padding(.horizontal, 18)
        .padding(.top, 20)
        .padding(.bottom, 26)
        .background(
            theme.hudSurfaceColor
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18))
                .shadow(color: Color.black.opacity(theme.isDark ? 0.35 : 0.08), radius: 14, y: -4)
                .ignoresSafeArea(edges: .bottom)
        )
    }
}
