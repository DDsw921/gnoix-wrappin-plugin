//
//  LocationSelectionCard.swift
//  WrapPinLocation
//
//  一比一移植自 WrapPin 的 Features/Map/LocationSelectionCard.swift。
//
//  这是「区域内容框」：地图上方/底部的玻璃卡片，包含
//    · 蓝色 mappin 图标 + 地点名 + 地址 + 「复制坐标」胶囊
//    · 右上角收藏（心形）/ 清除（x）
//    · 模拟坐标方式（GCJ-02 / WGS84 分段控件 + 一句建议）
//    · 主按钮（开始 / 更换 / 停止并恢复 / 重试）
//    · 步行 / 驾车预览两个次按钮
//    · 底部状态文案（失败时红字）
//
//  与 WrapPin 的差别只在数据来源：那边是 LocationTarget + DeviceSessionPhase，
//  这里是 Place + SessionState。
//

import SwiftUI
import UIKit

struct LocationSelectionCard: View {

    @Environment(\.isEmbeddedMapPanel) private var isEmbeddedMapPanel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let location: Place?
    let isFavourite: Bool
    let isResolvingAddress: Bool
    let isPaired: Bool
    let state: SessionState
    /// 当前正在模拟的地点名（用于「当前使用 X。更新后将移动到 Y。」）
    let activePlaceName: String?
    /// 选中的这个点是不是「正在模拟的那个点」
    let isActiveTarget: Bool
    let coordinateMode: CoordinateMode
    let routeError: String?
    @Binding var isCollapsed: Bool

    let onCoordinateModeChange: (CoordinateMode) -> Void
    let onToggleFavourite: () -> Void
    let onClearSelection: () -> Void
    let onPreviewRoute: (RouteKind) -> Void
    let onStart: () -> Void
    let onStop: () -> Void
    var onDockContentHeightChanged: ((CGFloat) -> Void)? = nil

    @State private var panelDrag: CGFloat = 0
    private var expansion: CGFloat { min(1, max(0, (isCollapsed ? 0 : 1) - panelDrag / 220)) }

    @State private var didCopyCoordinates = false
    @State private var isConfirmingStop = false
    @State private var dockHeaderHeight: CGFloat = 0
    @State private var dockDetailsHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            if location != nil && !isEmbeddedMapPanel {
                MapPanelDisclosure(isCollapsed: $isCollapsed) { panelDrag = $0 }
            }
            if let location, let onDockContentHeightChanged {
                dockContent(for: location, onHeightChanged: onDockContentHeightChanged)
            } else {
                cardContent
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
        }
        .padding(.top, location == nil ? 16 : 0)
        .background {
            if !isEmbeddedMapPanel {
                Color.clear
                    .liquidGlassSurface(
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous),
                        prominentShadow: true
                    )
            }
        }
        .confirmationDialog(
            "结束模拟并恢复这台 iPhone 的真实位置？",
            isPresented: $isConfirmingStop,
            titleVisibility: .visible
        ) {
            Button("停止并恢复", role: .destructive, action: onStop)
            Button("继续模拟", role: .cancel) {}
        } message: {
            Text("插件会结束当前模拟，并把位置还原成真实位置。")
        }
    }

    // MARK: 卡片主体

    private func dockContent(for location: Place, onHeightChanged: @escaping (CGFloat) -> Void) -> some View {
        VStack(spacing: 0) {
            locationHeader(for: location)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.bottom, 5)
                .readHeight { dockHeaderHeight = $0 }

            ScrollView {
                locationDetails
                    .padding(.horizontal, 16)
                    .padding(.top, 5)
                    .padding(.bottom, 12)
                    .fixedSize(horizontal: false, vertical: true)
                    .readHeight { dockDetailsHeight = $0 }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
        }
        .onChange(of: dockHeaderHeight + dockDetailsHeight, initial: true) { _, height in
            if height > 0 { onHeightChanged(height) }
        }
    }

    @ViewBuilder
    private var cardContent: some View {
        if let location {
            VStack(alignment: .leading, spacing: 16) {
                locationHeader(for: location)
                locationDetails
            }
        } else {
            HStack(spacing: 14) {
                Image(systemName: "hand.tap")
                    .font(.title2)
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 3) {
                    Text("选择位置")
                        .font(.headline)
                    Text("搜索地点，或轻点地图选取位置。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var locationDetails: some View {
        VStack(alignment: .leading, spacing: onDockContentHeightChanged == nil ? 16 : 10) {
            MapPanelDetails(progress: expansion) { coordinateModeSelection }

            Button(action: primaryAction) {
                HStack(spacing: 8) {
                    if isWorking {
                        ProgressView().controlSize(.small).frame(width: 18, height: 18)
                    } else {
                        Image(systemName: primarySymbol)
                            .font(.system(size: 17, weight: .semibold))
                    }
                    Text(primaryTitle)
                        .font(.body.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
            }
            .wrapPinPrimaryButton(tint: isActiveTarget ? .red : .blue)
            .disabled(isPrimaryDisabled)
            .animation(
                reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.82),
                value: primaryTitle
            )

            if canPreviewRoute {
                MapPanelDetails(progress: expansion) {
                    HStack(spacing: 8) {
                        routePreviewButton(for: .walking)
                        routePreviewButton(for: .driving)
                    }
                }
            }

            if let routeError {
                Text(routeError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isActive && !isActiveTarget {
                Button("停止并恢复", role: .destructive) {
                    isConfirmingStop = true
                }
                .wrapPinSecondaryButton(tint: .red)
                .frame(maxWidth: .infinity)
            }

            MapPanelDetails(progress: isRoutineStatus ? expansion : 1) {
                if !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
        }
    }

    // MARK: 坐标方式

    private var coordinateModeBinding: Binding<CoordinateMode> {
        Binding(
            get: { coordinateMode },
            set: { onCoordinateModeChange($0) }
        )
    }

    private var coordinateModeSelection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("模拟坐标方式")
                .font(.subheadline.weight(.semibold))

            Picker("模拟坐标方式", selection: coordinateModeBinding) {
                Text("GCJ-02 校正").tag(CoordinateMode.gcj02)
                Text("WGS84 原样").tag(CoordinateMode.wgs84)
            }
            .pickerStyle(.segmented)
            .disabled(isWorking)

            // v1.0.43：这段说明改成和上游 WrapPin 一字不差的两句（英文原文是
            // "For mainland China, try GCJ-02 first. If the position is off, switch to WGS84."
            // 与 "Outside mainland China, try WGS84 first. If the position is off, switch to GCJ-02."）。
            // 上游是按定位所在地推荐一个基准，这里按当前选中的基准给出对应的建议。
            Text(
                coordinateMode == .gcj02
                    ? "中国大陆境内优先用 GCJ-02；位置有偏差就换成 WGS84。"
                    : "中国大陆境外优先用 WGS84；位置有偏差就换成 GCJ-02。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if isActiveTarget {
                Text("切换方式会立即更新当前模拟位置。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func routePreviewButton(for mode: RouteKind) -> some View {
        Button {
            onPreviewRoute(mode)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: mode == .walking ? "figure.walk" : "car.fill")
                Text(mode == .walking ? "预览步行" : "预览驾车")
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity)
        }
        .wrapPinSecondaryButton()
        .disabled(isResolvingAddress)
    }

    // MARK: 头部

    @ViewBuilder
    private func locationHeader(for location: Place) -> some View {
        if dynamicTypeSize.isAccessibilitySize || isCollapsed {
            VStack(alignment: .leading, spacing: 6) {
                locationSummary(for: location)
                if !isCollapsed {
                    HStack(spacing: 4) {
                        Spacer()
                        locationActions
                    }
                }
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                locationSummary(for: location)
                Spacer(minLength: 0)
                locationActions
            }
        }
    }

    private func locationSummary(for location: Place) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mappin.and.ellipse")
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 32)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(location.displayTitle)
                    .font(.headline)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)

                if isCollapsed {
                    Text(compactPhaseTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(isActive ? .blue : .secondary)
                }

                if !isCollapsed {
                    Text(location.detail.isEmpty ? location.coordinate.formatted(5) : location.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 4 : 2)

                    Button {
                        copyCoordinates(for: location)
                    } label: {
                        Label(
                            didCopyCoordinates ? "坐标已复制" : "复制坐标",
                            systemImage: didCopyCoordinates ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(didCopyCoordinates ? .green : .blue)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            (didCopyCoordinates ? Color.green : Color.blue).opacity(0.12),
                            in: Capsule()
                        )
                        .frame(minHeight: 36, alignment: .leading)
                    }
                    .wrapPinGlassButtonStyle()
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.78),
                        value: didCopyCoordinates
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var locationActions: some View {
        Button(action: onToggleFavourite) {
            Image(systemName: isFavourite ? "heart.fill" : "heart")
                .font(.title3)
                .foregroundStyle(isFavourite ? .pink : .secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .wrapPinGlassButtonStyle()
        .disabled(isResolvingAddress)
        .accessibilityLabel(isFavourite ? "取消收藏" : "收藏此地点")

        if canClearSelection {
            Button(action: onClearSelection) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .wrapPinGlassButtonStyle()
            .accessibilityLabel("清除选中位置")
        }
    }

    private func copyCoordinates(for location: Place) {
        UIPasteboard.general.string = String(
            format: "%.6f, %.6f",
            locale: Locale(identifier: "en_US_POSIX"),
            location.coordinate.latitude,
            location.coordinate.longitude
        )
        didCopyCoordinates = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            didCopyCoordinates = false
        }
    }

    // MARK: 状态推导

    private var isActive: Bool { state.isActive }
    private var isWorking: Bool { state.isBusy }

    private var compactPhaseTitle: String {
        switch state {
        case .fixed, .route, .paused: return "正在模拟位置"
        case .restoring: return "正在恢复真实位置"
        case .preparing: return "连接中…"
        case .failed: return "连接失败"
        case .idle: return isPaired ? "已就绪" : "需要配对"
        }
    }

    /// 只重复按钮已说过的话的状态文案，收起时不显示。
    private var isRoutineStatus: Bool {
        switch state {
        case .idle: return isPaired
        case .fixed, .route, .paused: return isActiveTarget
        default: return false
        }
    }

    private var primaryTitle: String {
        switch state {
        case .preparing: return "正在准备…"
        case .restoring: return "正在恢复…"
        case .fixed, .route, .paused:
            return isActiveTarget ? "停止并恢复" : "更换模拟位置"
        case .failed: return "重试"
        case .idle: return "开始模拟定位"
        }
    }

    private var primarySymbol: String {
        switch state {
        case .fixed, .route, .paused: return isActiveTarget ? "stop.circle.fill" : "location.fill"
        case .failed: return "arrow.clockwise"
        case .idle: return "location.fill"
        case .preparing, .restoring: return "hourglass"
        }
    }

    private var isPrimaryDisabled: Bool {
        isResolvingAddress || isWorking || (!isPaired && !isActive)
    }

    private var canClearSelection: Bool {
        switch state {
        case .idle, .failed: return true
        case .fixed, .route, .paused: return !isActiveTarget
        case .preparing, .restoring: return false
        }
    }

    private var canPreviewRoute: Bool {
        switch state {
        case .idle, .fixed, .route, .paused: return true
        default: return false
        }
    }

    private var statusMessage: String {
        let current = activePlaceName ?? "当前位置"
        switch state {
        case .idle:
            return isPaired
                ? "准备就绪后点开始；停止会恢复这台 iPhone 的真实位置。"
                : "先导入配对文件，才能控制这台 iPhone 的位置。"
        case .preparing(let step):
            // v1.0.43：这里原来会拼上实时进度（「正在试哪个端口 / 跳过了哪个」），
            // 真机上那段字一直在跳，把「正在建立安全会话」下面撑成一堆日志。
            // 现在卡片只说当前阶段一句话，细节全部留给「连接状态 → 诊断日志」。
            return step
        case .fixed, .route, .paused:
            if !isActiveTarget, let location {
                return "当前使用 \(current)。更新后将移动到 \(location.displayTitle)。"
            }
            return "这台 iPhone 正在使用 \(current)。停止并恢复会结束模拟并还原真实位置。"
        case .restoring:
            return "正在恢复真实位置，请保持插件打开直到完成。"
        case .failed:
            // v1.0.41：失败原因由顶部提示条负责（可滚动），这里不再重复一大段红字。
            return ""
        }
    }

    private func primaryAction() {
        if isActiveTarget {
            isConfirmingStop = true
        } else {
            onStart()
        }
    }
}
