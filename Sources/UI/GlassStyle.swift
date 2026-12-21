//
//  GlassStyle.swift
//  WrapPinLocation
//
//  液体玻璃质感 + 按压交互。
//
//  iOS 26 的 Liquid Glass 无法直接调用（需要新 SDK 的 .glassEffect），
//  这里用「超薄材质 + 左上到右下的高光渐变 + 双层描边 + 柔和外阴影」模拟同样的观感：
//  半透明、边缘有一道亮线、按下去会轻微缩小并回弹。
//

import SwiftUI
import UIKit

// MARK: - 玻璃背景

/// 任意形状上的液体玻璃底。
struct LiquidGlass<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color = .clear

    func body(content: Content) -> some View {
        content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        // 左上偏亮、右下偏暗，模拟玻璃的折射方向
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.34),
                                    Color.white.opacity(0.06),
                                    Color.white.opacity(0.16)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .blendMode(.plusLighter)
                    }
                    .overlay {
                        if tint != .clear {
                            shape.fill(tint.opacity(0.14))
                        }
                    }
                    .overlay {
                        // 双层描边：外圈细白线 + 内圈极淡的分隔线，是「玻璃边」的关键
                        shape
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.62),
                                        Color.white.opacity(0.10),
                                        Color.white.opacity(0.34)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.9
                            )
                    }
                    .shadow(color: Color.black.opacity(0.10), radius: 14, x: 0, y: 5)
            }
    }
}

extension View {
    /// 给任意视图套一层液体玻璃（形状自定）。
    func liquidGlass<S: Shape>(_ shape: S, tint: Color = .clear) -> some View {
        modifier(LiquidGlass(shape: shape, tint: tint))
    }

    /// 胶囊玻璃底。
    func glassCapsule(tint: Color = .clear) -> some View {
        liquidGlass(Capsule(), tint: tint)
    }

    /// 圆角矩形玻璃底。
    func glassRounded(_ radius: CGFloat, tint: Color = .clear) -> some View {
        liquidGlass(RoundedRectangle(cornerRadius: radius, style: .continuous), tint: tint)
    }
}

// MARK: - 按压交互

/// 按下轻微缩小 + 松手回弹，并带一次轻触觉反馈。
struct PressableButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.93
    var haptic: UIImpactFeedbackGenerator.FeedbackStyle? = .light

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .brightness(configuration.isPressed ? 0.04 : 0)
            .animation(.spring(response: 0.26, dampingFraction: 0.62), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                guard pressed, let haptic else { return }
                let generator = UIImpactFeedbackGenerator(style: haptic)
                generator.impactOccurred()
            }
    }
}

// MARK: - 圆形玻璃按钮

/// 主界面右侧 / 右上角那种圆形玻璃按钮。
/// `filled` 为真时是「白底 + 彩色图标」，而不是彩底白图标 —— 与 WrapPin 一致。
struct GlassCircleButton: View {
    let icon: String
    var tint: Color = .primary
    var size: CGFloat = 40
    var iconSize: CGFloat = 16
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .glassCapsule()
        }
        .buttonStyle(PressableButtonStyle())
    }
}
