//
//  MapPanelKit.swift
//  WrapPinLocation
//
//  一比一移植自 WrapPin 的 Features/Map/MapPanelDisclosure.swift 与 Home/MapLayoutMetrics.swift。
//
//  这几个类型是 WrapPin 主界面「手感」的来源：
//    · MapPanelViewport  顶部搜索区：内容矮就贴着内容高度，内容高就在安全区内滚动；
//    · MapPanelDisclosure 卡片上的小把手（38×5 胶囊），拖动切换折叠；
//    · MapPanelDetails   折叠时把细节高度按 progress 压扁（不是简单消失）；
//    · DockDetentPhysics 底部卡片的橡皮筋阻尼 + 惯性吸附到最近档位。
//
//  唯一改动：WrapPin 用 .onGeometryChange（iOS 18+），本插件部署目标 iOS 17，
//  统一换成基于 preference 的 readHeight(_:)。
//

import SwiftUI
import UIKit

// MARK: - 高度测量（替代 .onGeometryChange）

private struct HeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct HeightReader: ViewModifier {
    let onChange: (CGFloat) -> Void

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: HeightPreferenceKey.self, value: proxy.size.height)
                }
            )
            .onPreferenceChange(HeightPreferenceKey.self) { height in
                onChange(height)
            }
    }
}

extension View {
    /// 量一次自身高度并回调（等价 WrapPin 的 .onGeometryChange）。
    func readHeight(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        modifier(HeightReader(onChange: onChange))
    }
}

// MARK: - 环境值：是否嵌在底部卡片里

private struct EmbeddedMapPanelKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// true 表示这个内容已经在底部浮层卡片里，不要再自绘一层玻璃底 / 把手。
    var isEmbeddedMapPanel: Bool {
        get { self[EmbeddedMapPanelKey.self] }
        set { self[EmbeddedMapPanelKey.self] = newValue }
    }
}

// MARK: - 折叠把手

/// 只有把手接管拖拽，卡片里的按钮与滚动保持独立。
struct MapPanelDisclosure: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isCollapsed: Bool
    var onDragChanged: (CGFloat) -> Void = { _ in }
    @GestureState private var translation: CGFloat = 0

    var body: some View {
        Capsule()
            .fill(.secondary.opacity(0.4))
            .frame(width: 36, height: 5)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($translation) { value, state, _ in
                        if abs(value.translation.height) > abs(value.translation.width) {
                            state = value.translation.height
                        }
                    }
                    .onEnded { value in
                        guard abs(value.translation.height) > 36,
                              abs(value.translation.height) > abs(value.translation.width) else { return }
                        setCollapsed(value.translation.height > 0)
                    }
            )
            .onChange(of: translation) { _, value in onDragChanged(value) }
            .accessibilityElement()
            .accessibilityLabel("路线面板把手")
    }

    private func setCollapsed(_ collapsed: Bool) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84)) {
            isCollapsed = collapsed
        }
    }
}

// MARK: - 按进度展开的细节

/// 只保留一份细节视图，拖动时按 progress 露出高度（WrapPin 的折叠手感）。
struct MapPanelDetails<Content: View>: View {

    let progress: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        content()
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .readHeight { contentHeight = $0 }
            .frame(height: contentHeight * progress, alignment: .top)
            .opacity(progress)
            .clipped()
            .allowsHitTesting(progress > 0.95)
            .accessibilityHidden(progress < 0.95)
    }
}

// MARK: - 顶部面板视口

/// 内容矮就贴内容，内容高就在 maximumHeight 内滚动。
struct MapPanelViewport<Content: View>: View {

    let maximumHeight: CGFloat
    @ViewBuilder var content: () -> Content
    @State private var contentHeight: CGFloat?

    var body: some View {
        ScrollView(.vertical) {
            content()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .readHeight { contentHeight = $0 }
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(contentHeight ?? maximumHeight, maximumHeight), alignment: .top)
    }
}

// MARK: - 档位物理

/// 速度感知的吸附 + 橡皮筋阻尼，和系统底部面板手感一致。
enum DockDetentPhysics {

    static func rubberBandedHeight(raw: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        if raw < minimum {
            let overscroll = minimum - raw
            return minimum - (overscroll * 0.22) / (1 + overscroll / 120)
        } else if raw > maximum {
            let overscroll = raw - maximum
            return maximum + (overscroll * 0.22) / (1 + overscroll / 120)
        }
        return raw
    }

    static func targetDetentIndex(
        currentIndex: Int,
        heights: [CGFloat],
        translation: CGFloat,
        predictedTranslation: CGFloat
    ) -> Int {
        guard heights.indices.contains(currentIndex) else { return currentIndex }
        let projectedHeight = heights[currentIndex] - predictedTranslation
        var bestIndex = currentIndex
        var bestDistance = abs(heights[currentIndex] - projectedHeight)
        for index in heights.indices {
            let distance = abs(heights[index] - projectedHeight)
            if distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        // 一次有意的轻扫没过中点，也往扫动方向走一档
        if bestIndex == currentIndex {
            let velocityDelta = predictedTranslation - translation
            if velocityDelta < -80 || translation < -44 {
                bestIndex = min(heights.count - 1, currentIndex + 1)
            } else if velocityDelta > 80 || translation > 44 {
                bestIndex = max(0, currentIndex - 1)
            }
        }
        return bestIndex
    }
}

// MARK: - 浮层卡片底

/// 底部浮层卡片统一的玻璃底（圆角 32 + 突出阴影）。
struct MapFloatingPanelBackground: View {

    var isExpanded: Bool = false

    var body: some View {
        Color.clear
            .liquidGlassSurface(
                in: RoundedRectangle(cornerRadius: 32, style: .continuous),
                prominentShadow: true
            )
    }
}

// MARK: - 布局尺寸

/// 只保留 iPhone 竖屏实际用到的那部分 MapLayoutMetrics。
enum WarpPinLayoutMetrics {

    static func compactHeaderMaxHeight(availableHeight: CGFloat, isSearching: Bool) -> CGFloat {
        if isSearching {
            return max(220, availableHeight - 16)
        }
        return max(140, availableHeight * (availableHeight < 640 ? 0.40 : 0.44))
    }

    /// 返回 [收起, 半开, 全开] 三档高度。
    static func dockHeights(
        availableHeight: CGFloat,
        topClearance: CGFloat,
        mapControlsHeight: CGFloat,
        compactContentHeight: CGFloat,
        expandedContentHeight: CGFloat,
        warningSpace: CGFloat,
        pinsLocationHeader: Bool
    ) -> [CGFloat] {
        let maximum = max(200, availableHeight - 8)
        let clearanceLimit = availableHeight - topClearance - mapControlsHeight - 16
        let defaultMedium = availableHeight * (availableHeight < 640 ? 0.44 : 0.48)

        var mediumLimit: CGFloat
        if pinsLocationHeader {
            if clearanceLimit < defaultMedium {
                mediumLimit = max(168, clearanceLimit)
            } else {
                mediumLimit = min(availableHeight * 0.56, clearanceLimit)
            }
        } else {
            mediumLimit = min(defaultMedium, max(168, clearanceLimit))
        }

        let compactFloor: CGFloat = availableHeight < 640 ? 148 : 180
        let compactCap: CGFloat = availableHeight < 640
            ? max(compactFloor, availableHeight * 0.36)
            : maximum
        let compact = min(
            maximum,
            min(compactCap, max(compactFloor, compactContentHeight + warningSpace + 44))
        )
        let expandedContent = expandedContentHeight + warningSpace + 44
        let medium = min(maximum, max(compact, min(mediumLimit, expandedContent)))
        let full = min(maximum, max(medium + 32, expandedContent))
        return [compact, medium, full]
    }
}
