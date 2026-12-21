//
//  WarpPinGlass.swift
//  WrapPinLocation
//
//  一比一移植自 WrapPin（github.com/suversal/WrapPin）的 LiquidGlassStyle.swift。
//
//  原实现分三支：iOS 26+ 用系统 .glassEffect / GlassEffectContainer，
//  iOS 18–25 用「regularMaterial + 顶部高光边 + 外阴影」的回退方案。
//  本插件编译用的 SDK 是 Xcode 16（iOS 18），没有 Glass 相关 API，
//  所以这里**只保留回退分支**——真机观感与 WrapPin 在 iOS 18–25 上完全一致。
//
//  与旧的 GlassStyle.swift 的差别（这就是之前「看着不像」的原因）：
//    · 底色用 .regularMaterial 而不是 .ultraThinMaterial（更白、更实）；
//    · 高光不是整块 plusLighter 叠加，而是只在描边上做「左上白→右下黑」的一圈线；
//    · 阴影更克制：radius 12 / y 5（突出卡片 20 / 9）。
//

import SwiftUI
import UIKit

// MARK: - 玻璃表面

private struct LiquidGlassSurfaceModifier<S: InsettableShape>: ViewModifier {

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    let shape: S
    let tint: Color?
    let interactive: Bool
    let prominentShadow: Bool

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .contentShape(shape)
                .background(flatFill, in: shape)
                .overlay { flatBorder }
                .shadow(color: .black.opacity(prominentShadow ? 0.18 : 0.10),
                        radius: prominentShadow ? 16 : 10,
                        y: prominentShadow ? 8 : 4)
        } else {
            content
                .contentShape(shape)
                .background { frosted }
                .shadow(color: shadowColor,
                        radius: prominentShadow ? 20 : 12,
                        y: prominentShadow ? 9 : 5)
        }
    }

    // 表达式拆开写：整条链式修饰符会让类型检查器超时（-O + WMO 下更容易踩）

    private var flatFill: Color {
        tint?.opacity(0.14) ?? Color(uiColor: .secondarySystemBackground)
    }

    private var flatBorder: some View {
        shape.strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10), lineWidth: 0.75)
    }

    private var shadowColor: Color {
        let alpha: Double
        if colorScheme == .dark {
            alpha = prominentShadow ? 0.36 : 0.22
        } else {
            alpha = prominentShadow ? 0.16 : 0.10
        }
        return Color.black.opacity(alpha)
    }

    private var tintOverlay: Color {
        guard let tint else { return .clear }
        return tint.opacity(colorScheme == .dark ? 0.20 : 0.12)
    }

    /// 玻璃边：左上偏白、右下偏黑的一圈细线，这是「看着像玻璃」的关键。
    private var rim: LinearGradient {
        LinearGradient(
            colors: [
                .white.opacity(colorScheme == .dark ? 0.26 : 0.65),
                .white.opacity(colorScheme == .dark ? 0.06 : 0.14),
                .black.opacity(colorScheme == .dark ? 0.25 : 0.06)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var frosted: some View {
        shape
            .fill(.regularMaterial)
            .overlay { shape.fill(tintOverlay) }
            .overlay { shape.strokeBorder(rim, lineWidth: 0.85) }
    }
}

extension View {

    /// 原生观感的液体玻璃底（iOS 18–25 回退实现）。
    func liquidGlassSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        prominentShadow: Bool = false
    ) -> some View {
        modifier(
            LiquidGlassSurfaceModifier(
                shape: shape,
                tint: tint,
                interactive: interactive,
                prominentShadow: prominentShadow
            )
        )
    }

    /// 地图上浮动的可交互玻璃控件（胶囊 / 圆形）。
    func liquidGlassControl<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil
    ) -> some View {
        liquidGlassSurface(in: shape, tint: tint, interactive: true, prominentShadow: false)
    }
}

// MARK: - 按压反馈

/// WrapPin 的按压反馈：弹簧缩放 0.94 + 透明度 0.88。
struct TactilePressButtonStyle: ButtonStyle {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var pressedScale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.72),
                value: configuration.isPressed
            )
    }
}

extension View {
    /// 玻璃按钮统一用这套按压反馈。
    func wrapPinGlassButtonStyle(pressedScale: CGFloat = 0.94) -> some View {
        buttonStyle(TactilePressButtonStyle(pressedScale: pressedScale))
    }
}

// MARK: - 主 / 次按钮

/// 主按钮：胶囊实底 + 顶部高光边 + 同色阴影（WrapPin 的 LegacyProminentCapsuleButtonStyle）。
struct WrapPinPrimaryButtonStyle: ButtonStyle {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .background { capsule }
            .shadow(color: isEnabled ? tint.opacity(0.28) : .clear,
                    radius: configuration.isPressed ? 4 : 10,
                    y: configuration.isPressed ? 2 : 5)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.75),
                value: configuration.isPressed
            )
    }

    private var capsule: some View {
        Capsule()
            .fill(isEnabled ? tint : Color(uiColor: .secondarySystemFill))
            .overlay {
                if isEnabled {
                    Capsule().strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.32), .clear],
                                       startPoint: .top, endPoint: .bottom),
                        lineWidth: 0.8
                    )
                }
            }
    }
}

/// 次按钮：淡色胶囊 + 细描边（LegacySecondaryCapsuleButtonStyle）。
struct WrapPinSecondaryButtonStyle: ButtonStyle {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    let tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .foregroundStyle(foreground)
            .background { capsule }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.75),
                value: configuration.isPressed
            )
    }

    private var foreground: Color {
        if !isEnabled { return .secondary }
        return tint ?? .primary
    }

    private var capsule: some View {
        Capsule()
            .fill(tint.map { $0.opacity(colorScheme == .dark ? 0.18 : 0.11) }
                  ?? Color(uiColor: .secondarySystemFill))
            .overlay {
                Capsule().strokeBorder(
                    (tint ?? Color.primary).opacity(colorScheme == .dark ? 0.22 : 0.12),
                    lineWidth: 0.75
                )
            }
    }
}

extension View {
    func wrapPinPrimaryButton(tint: Color = .blue) -> some View {
        buttonStyle(WrapPinPrimaryButtonStyle(tint: tint))
    }

    func wrapPinSecondaryButton(tint: Color? = nil) -> some View {
        buttonStyle(WrapPinSecondaryButtonStyle(tint: tint))
    }
}

// MARK: - 呼吸光晕

/// 状态点 / 模拟位置用的呼吸光晕（LivePulseRing）。
struct LivePulseRing: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let color: Color
    var diameter: CGFloat = 14
    var isActive: Bool = true

    @State private var isPulsing = false

    var body: some View {
        Circle()
            .fill(color.opacity(0.10))
            .overlay { Circle().strokeBorder(color.opacity(0.32), lineWidth: 1.25) }
            .frame(width: diameter, height: diameter)
            .scaleEffect(isPulsing ? 1.55 : 0.92)
            .opacity(isActive && !reduceMotion ? (isPulsing ? 0 : 0.75) : 0)
            .onAppear {
                guard isActive, !reduceMotion else { return }
                startPulse()
            }
            .onChange(of: isActive) { _, active in
                if active, !reduceMotion {
                    startPulse()
                } else {
                    isPulsing = false
                }
            }
    }

    private func startPulse() {
        isPulsing = false
        withAnimation(.easeOut(duration: 2.4).repeatForever(autoreverses: false)) {
            isPulsing = true
        }
    }
}
