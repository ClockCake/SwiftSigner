import SwiftUI

/// 应用明暗外观切换模式
enum AppearanceMode: String, CaseIterable, Identifiable, Codable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色模式"
        case .dark: return "深色模式"
        }
    }

    var shortTitle: String {
        switch self {
        case .system: return "自动"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var iconName: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max.fill"
        case .dark: return "moon.stars.fill"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// 液态玻璃（Liquid Glass）流体光晕背景层
/// 自适应 Light / Dark Mode，为上层玻璃材质提供柔和的光学折射色彩场
struct LiquidAmbientBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            (colorScheme == .dark
                ? Color(red: 0.04, green: 0.06, blue: 0.11)
                : Color(red: 0.94, green: 0.96, blue: 0.99))
                .ignoresSafeArea()

            if !reduceTransparency {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    let height = proxy.size.height

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.cyan.opacity(colorScheme == .dark ? 0.24 : 0.22),
                                    Color.blue.opacity(colorScheme == .dark ? 0.12 : 0.08),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: 12,
                                endRadius: max(width, height) * 0.48
                            )
                        )
                        .frame(width: max(width, height) * 0.85, height: max(width, height) * 0.85)
                        .offset(x: -width * 0.25, y: -height * 0.18)
                        .blur(radius: 40)

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color.indigo.opacity(colorScheme == .dark ? 0.26 : 0.16),
                                    Color.teal.opacity(colorScheme == .dark ? 0.10 : 0.06),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: 10,
                                endRadius: max(width, height) * 0.45
                            )
                        )
                        .frame(width: max(width, height) * 0.78, height: max(width, height) * 0.78)
                        .offset(x: width * 0.30, y: height * 0.34)
                        .blur(radius: 48)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
    }
}

/// 液态玻璃容器修饰器：
/// - iOS 26+ 调用系统原生 `.glassEffect(_:in:)` 实时光学透镜材质
/// - iOS 18.x 使用多层超薄毛玻璃 + 对角高光折射边缘 + 内部镜面微光实现高保真向下兼容
/// - 自动遵循系统“降低透明度”无障碍设置与明暗双色对比度
private struct LiquidGlassCardModifier: ViewModifier {
    let cornerRadius: CGFloat
    let interactive: Bool
    let tintColor: Color?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        if reduceTransparency {
            content
                .background(
                    shape.fill(
                        colorScheme == .dark
                            ? Color(red: 0.11, green: 0.14, blue: 0.20)
                            : Color.white
                    )
                )
                .overlay(
                    shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                )
        } else {
            glassBody(content: content, shape: shape)
        }
    }

    @ViewBuilder
    private func glassBody(content: Content, shape: RoundedRectangle) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if interactive {
                if let tintColor {
                    content
                        .glassEffect(.regular.tint(tintColor).interactive(), in: shape)
                } else {
                    content
                        .glassEffect(.regular.interactive(), in: shape)
                }
            } else {
                if let tintColor {
                    content
                        .glassEffect(.regular.tint(tintColor), in: shape)
                } else {
                    content
                        .glassEffect(.regular, in: shape)
                }
            }
        } else {
            fallbackOpticalGlass(content: content, shape: shape)
        }
        #else
        fallbackOpticalGlass(content: content, shape: shape)
        #endif
    }

    private func fallbackOpticalGlass(content: Content, shape: RoundedRectangle) -> some View {
        let topSpecular = colorScheme == .dark ? Color.white.opacity(0.36) : Color.white.opacity(0.85)
        let midSpecular = colorScheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.28)
        let bottomSpecular = colorScheme == .dark ? Color.cyan.opacity(0.20) : Color.blue.opacity(0.18)
        let shadowColor = colorScheme == .dark ? Color.black.opacity(0.34) : Color.blue.opacity(0.08)

        return content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)

                    if let tintColor {
                        shape.fill(tintColor.opacity(colorScheme == .dark ? 0.16 : 0.11))
                    }

                    // 顶部镜面漫反射光泽层
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.10 : 0.42),
                            Color.white.opacity(0.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .center
                    )
                    .clipShape(shape)
                }
            }
            .overlay {
                // 液态玻璃标志性的双侧折射高光描边
                shape.strokeBorder(
                    LinearGradient(
                        colors: [topSpecular, midSpecular, bottomSpecular],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.1
                )
            }
            .shadow(color: shadowColor, radius: 16, x: 0, y: 8)
    }
}

/// 胶囊形态液态玻璃修饰器（用于悬浮按钮、状态徽章、顶栏外观切换器）
private struct LiquidGlassCapsuleModifier: ViewModifier {
    let interactive: Bool
    let tintColor: Color?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(
                    Capsule().fill(
                        tintColor?.opacity(0.22)
                            ?? (colorScheme == .dark ? Color(white: 0.18) : Color(white: 0.92))
                    )
                )
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))
        } else {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) {
                if interactive {
                    if let tintColor {
                        content.glassEffect(.regular.tint(tintColor).interactive(), in: Capsule())
                    } else {
                        content.glassEffect(.regular.interactive(), in: Capsule())
                    }
                } else {
                    if let tintColor {
                        content.glassEffect(.regular.tint(tintColor), in: Capsule())
                    } else {
                        content.glassEffect(.regular, in: Capsule())
                    }
                }
            } else {
                fallbackCapsule(content: content)
            }
            #else
            fallbackCapsule(content: content)
            #endif
        }
    }

    private func fallbackCapsule(content: Content) -> some View {
        content
            .background {
                ZStack {
                    Capsule().fill(.thinMaterial)
                    if let tintColor {
                        Capsule().fill(tintColor.opacity(colorScheme == .dark ? 0.22 : 0.14))
                    }
                }
            }
            .overlay {
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.42 : 0.88),
                            Color.white.opacity(0.10),
                            (tintColor ?? .cyan).opacity(0.28)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
            .shadow(
                color: (tintColor ?? .black).opacity(colorScheme == .dark ? 0.28 : 0.10),
                radius: 10,
                x: 0,
                y: 4
            )
    }
}

/// 跨版本兼容的液态玻璃聚合容器（iOS 26+ 自动启用 GlassEffectContainer 形态融合）
struct AdaptiveGlassCluster<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    init(spacing: CGFloat = 12, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

/// 导航栏右上角快捷浅色 / 深色外观一键互切按钮（点击直接切换，不弹菜单）
struct ThemeQuickSwitchMenu: View {
    @Binding var mode: AppearanceMode
    @Environment(\.colorScheme) private var colorScheme

    private var isCurrentlyDark: Bool {
        switch mode {
        case .dark:
            return true
        case .light:
            return false
        case .system:
            return colorScheme == .dark
        }
    }

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) {
                mode = isCurrentlyDark ? .light : .dark
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isCurrentlyDark ? AppearanceMode.dark.iconName : AppearanceMode.light.iconName)
                    .font(.subheadline.weight(.semibold))
                Text(isCurrentlyDark ? AppearanceMode.dark.shortTitle : AppearanceMode.light.shortTitle)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .liquidGlassCapsule(interactive: true)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCurrentlyDark ? "当前深色模式，点击切换浅色模式" : "当前浅色模式，点击切换深色模式")
    }
}

extension View {
    /// 应用液态玻璃圆角卡片材质（interactive 为 true 时自动启用 iPad 触控板指针吸附效果）
    func liquidGlassCard(
        cornerRadius: CGFloat = 22,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        modifier(LiquidGlassCardModifier(cornerRadius: cornerRadius, interactive: interactive, tintColor: tint))
            .modifier(PointerHoverModifier(enabled: interactive))
    }

    /// 应用液态玻璃胶囊材质（interactive 为 true 时自动启用 iPad 触控板指针吸附高光）
    func liquidGlassCapsule(
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        modifier(LiquidGlassCapsuleModifier(interactive: interactive, tintColor: tint))
            .modifier(PointerHoverModifier(enabled: interactive))
    }
}

/// iPadOS 触控板 / 鼠标指针悬停高光修饰器
private struct PointerHoverModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
        } else {
            content
        }
    }
}
