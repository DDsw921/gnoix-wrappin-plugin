//
//  RoutePanel.swift
//  WrapPinLocation
//
//  「自定义路线」底部卡片：对齐 WrapPin 1.0.29 的路线面板形态。
//    路线点 + 计数
//    直线连接 / 步行中 / 驾车中  分段
//    搜索「选择起点」
//    ＋选择起点   /   地图选点
//    速度
//    预览路线 → 开始模拟
//
//  卡片浮在地图上，不挡住底图，所以地图仍然可以直接点选途经点。
//

import SwiftUI
import MapKit

public struct RoutePanel: View {

    @ObservedObject var vm: WrapPinViewModel

    /// 点「地图选点」时通知外层进入取点状态。
    var onPickOnMap: () -> Void
    /// 收起面板。
    var onClose: () -> Void

    @State private var query = ""
    @State private var showResults = false
    @State private var showSpeed = false

    public init(vm: WrapPinViewModel, onPickOnMap: @escaping () -> Void = {}, onClose: @escaping () -> Void = {}) {
        self.vm = vm
        self.onPickOnMap = onPickOnMap
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 34, height: 5)
                .padding(.top, 8)
                .padding(.bottom, 12)

            VStack(spacing: 12) {
                headerRow
                kindSegmented
                searchRow
                if showResults, !vm.results.isEmpty { resultsList }
                if !vm.routePoints.isEmpty { pointsList }
                actionRow
                speedRow
                footer
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .liquidGlassSurface(
            in: RoundedRectangle(cornerRadius: 32, style: .continuous),
            prominentShadow: true
        )
    }

    // MARK: 标题行

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("路线点")
                .font(.system(size: 16, weight: .semibold))
            Text("\(vm.routePoints.count)")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.primary.opacity(0.07), in: Capsule())

            Spacer(minLength: 0)

            if !vm.routePoints.isEmpty {
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        vm.clearRoute()
                        showResults = false
                    }
                } label: {
                    Text("清空")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(PressableButtonStyle(scale: 0.94, haptic: nil))
            }
        }
    }

    // MARK: 规划方式

    private var kindSegmented: some View {
        Picker("规划方式", selection: $vm.routeKind) {
            ForEach(RouteKind.allCases) { kind in
                Text(kind.panelTitle).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .onChange(of: vm.routeKind) { _, _ in
            vm.clearRoutePreview()
        }
    }

    // MARK: 搜索起点

    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)

            TextField(searchPlaceholder, text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { runSearch() }

            if vm.isSearching {
                ProgressView().scaleEffect(0.7)
            } else if !query.isEmpty {
                Button {
                    query = ""
                    vm.results = []
                    showResults = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var searchPlaceholder: String {
        switch vm.routePoints.count {
        case 0: return "选择起点"
        case 1: return "选择终点"
        default: return "添加途经点"
        }
    }

    private var resultsList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.results) { place in
                    Button {
                        vm.routePoints.append(RoutePoint(place: place))
                        vm.clearRoutePreview()
                        query = ""
                        vm.results = []
                        showResults = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "mappin")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(place.displayTitle)
                                    .font(.system(size: 14, weight: .medium))
                                    .lineLimit(1)
                                if !place.detail.isEmpty {
                                    Text(place.detail)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle(scale: 0.99, haptic: nil))
                    Divider().opacity(0.6)
                }
            }
        }
        .frame(maxHeight: 168)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 已选点

    private var pointsList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(vm.routePoints.enumerated()), id: \.element.id) { index, point in
                    HStack(spacing: 10) {
                        Text(roleTitle(index))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 22)
                            .background(badgeColor(index), in: Capsule())

                        Text(point.place.displayTitle)
                            .font(.system(size: 14))
                            .lineLimit(1)

                        Spacer(minLength: 0)

                        Button {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                vm.removeRoutePoint(point.id)
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(PressableButtonStyle(scale: 0.9, haptic: nil))
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxHeight: 150)
    }

    private func roleTitle(_ index: Int) -> String {
        if index == 0 { return "起点" }
        if index == vm.routePoints.count - 1 { return "终点" }
        return "途经 \(index)"
    }

    private func badgeColor(_ index: Int) -> Color {
        if index == 0 { return .green }
        if index == vm.routePoints.count - 1 { return .red }
        return .orange
    }

    // MARK: 取点

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                if let place = vm.selectedPlace {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                        vm.routePoints.append(RoutePoint(place: place))
                        vm.clearRoutePreview()
                    }
                } else {
                    showResults = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 14, weight: .medium))
                    Text("选择起点")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
            }
            .buttonStyle(PressableButtonStyle(scale: 0.96, haptic: .light))
            .disabled(vm.selectedPlace == nil)
            .opacity(vm.selectedPlace == nil ? 0.45 : 1)

            Button {
                onPickOnMap()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "location.north.line")
                        .font(.system(size: 14, weight: .medium))
                    Text("地图选点")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
            }
            .buttonStyle(PressableButtonStyle(scale: 0.96, haptic: .light))
        }
    }

    // MARK: 速度

    private var speedRow: some View {
        VStack(spacing: 8) {
            Button {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    showSpeed.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "speedometer")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("速度")
                        .font(.system(size: 13.5))
                    Spacer(minLength: 0)
                    Text(String(format: "%.1f km/h", vm.speedSetting.kmh))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: showSpeed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle(scale: 0.98, haptic: nil))

            if showSpeed {
                VStack(spacing: 8) {
                    Picker("档位", selection: $vm.speedPreset) {
                        ForEach(SpeedSetting.Preset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if vm.speedPreset == .custom {
                        HStack(spacing: 10) {
                            Slider(value: $vm.customSpeed, in: SpeedSetting.kmhRange, step: 1)
                            Text("\(Int(vm.customSpeed))")
                                .font(.system(size: 12, design: .monospaced))
                                .frame(width: 30, alignment: .trailing)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: 底部

    private var footer: some View {
        VStack(spacing: 10) {
            if let error = vm.routeError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }

            if let path = vm.previewPath {
                if vm.previewPaths.count > 1 {
                    routeCandidates
                }
                previewMetrics(path)
                startButtons
            } else {
                previewButton
            }
        }
    }

    /// 多条候选路线（对齐 WrapPin：地图上同时画几条，点一条就选中它）。
    private var routeCandidates: some View {
        VStack(spacing: 6) {
            ForEach(Array(vm.previewPaths.enumerated()), id: \.offset) { index, path in
                let selected = index == vm.selectedRouteIndex
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                        vm.selectRoute(at: index)
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 14))
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        Text("路线 \(index + 1)")
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        Spacer(minLength: 0)
                        Text(String(format: "%.2f km", path.totalDistance / 1000))
                        Text("·")
                        Text(estimatedTime(path))
                    }
                    .font(.system(size: 12.5).monospacedDigit())
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05))
                    )
                }
                .buttonStyle(PressableButtonStyle(scale: 0.98, haptic: .light))
            }
        }
    }

    private func previewMetrics(_ path: RoutePath) -> some View {
        HStack(spacing: 10) {
            Text(String(format: "%.2f km", path.totalDistance / 1000))
            Text("·")
            Text(estimatedTime(path))
            Spacer(minLength: 0)
            Button {
                vm.saveCurrentRoute()
            } label: {
                Label("收藏", systemImage: "star")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(PressableButtonStyle(scale: 0.94, haptic: nil))
        }
        .font(.system(size: 12.5))
        .foregroundStyle(.secondary)
    }

    private var startButtons: some View {
        HStack(spacing: 10) {
            Button {
                Task { await vm.buildRoutePreview() }
            } label: {
                Text("重新预览")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 23, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle(scale: 0.97, haptic: nil))

            Button {
                Task {
                    await vm.startRoute()
                    if vm.session.state.isActive { onClose() }
                }
            } label: {
                startLabel
            }
            .buttonStyle(PressableButtonStyle(scale: 0.97, haptic: .medium))
            .disabled(vm.isBuildingRoute || vm.session.state.isBusy)
        }
    }

    private var startLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: "play.fill")
                .font(.system(size: 13, weight: .semibold))
            Text(vm.isBuildingRoute ? "准备中…" : "开始模拟")
                .font(.system(size: 15, weight: .semibold))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .frame(height: 46)
        .background(Color.accentColor,
                    in: RoundedRectangle(cornerRadius: 23, style: .continuous))
    }

    private var previewButton: some View {
        Button {
            Task { await vm.buildRoutePreview() }
        } label: {
            previewLabel
        }
        .buttonStyle(PressableButtonStyle(scale: 0.97, haptic: nil))
        .disabled(!canPreview || vm.isBuildingRoute)
    }

    private var previewLabel: some View {
        HStack(spacing: 7) {
            if vm.isBuildingRoute {
                ProgressView().scaleEffect(0.8)
            } else {
                Image(systemName: footerIcon)
                    .font(.system(size: 14, weight: .medium))
            }
            Text(vm.isBuildingRoute ? "正在规划…" : "预览路线")
                .font(.system(size: 15, weight: .semibold))
        }
        .foregroundStyle(canPreview ? Color.primary : Color.secondary)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
        .background(canPreview ? Color.primary.opacity(0.09) : Color.primary.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    private var canPreview: Bool {
        vm.routePoints.count >= 2 && !vm.isBuildingRoute
    }

    private var footerIcon: String {
        switch vm.routeKind {
        case .straightLine: return "point.topleft.down.to.point.bottomright.curvepath"
        case .walking: return "figure.walk"
        case .driving: return "car.fill"
        }
    }

    private func runSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        showResults = true
        vm.searchText = trimmed
        Task { await vm.runSearch() }
    }

    private func estimatedTime(_ path: RoutePath) -> String {
        guard let eta = path.eta(from: 0, metersPerSecond: vm.speedSetting.metersPerSecond) else { return "—" }
        let minutes = Int(eta / 60)
        if minutes >= 60 {
            return "\(minutes / 60) 小时 \(minutes % 60) 分"
        }
        return "\(max(1, minutes)) 分钟"
    }
}

extension RouteKind {
    /// 面板里用的文案，比 `title` 更口语一点（对齐 WrapPin：直线连接 / 步行中 / 驾车中）。
    var panelTitle: String {
        switch self {
        case .straightLine: return "直线连接"
        case .walking: return "步行中"
        case .driving: return "驾车中"
        }
    }
}
