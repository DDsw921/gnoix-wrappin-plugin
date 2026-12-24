//
//  RootView.swift
//  WrapPinLocation
//
//  主界面。布局一比一照 WrapPin（github.com/suversal/WrapPin）的
//  Features/Home/HomeView.swift + Features/Map/* 重写：
//
//    顶部  MapPanelViewport{ MapSearchBar（搜索框内嵌 国内/海外 胶囊）
//                            结果列表（搜索后）
//                            ConnectionBadge（呼吸光点 + 已就绪 ›）+ 路线/收藏/设置 三个圆按钮 }
//    地图  蓝点 + 选中点蓝针 + 模拟位置绿点 + 路线折线
//    右侧  右下角白底蓝箭头（回到当前位置）
//    底部  三档可拖拽的玻璃卡片（把手 + LocationSelectionCard / 空状态提示）
//    路线  自定义路线模式：顶部返回条 + 底部 RoutePanel（点地图加点）
//
//  与旧版的差别就是「像不像」：玻璃改用 WrapPin 的 regularMaterial + 高光描边方案，
//  卡片统一 32 圆角 + 突出阴影，按钮统一 0.94 弹簧按压，国内/海外收进搜索框内部。
//

import SwiftUI
import MapKit
import UIKit
import Combine

public struct RootView: View {

    @ObservedObject var vm: WrapPinViewModel

    @State private var showSearchResults = false
    /// 路线模式：点「地图选点」后为 true，提示可以在地图上取点。
    @State private var routePicking = false

    @FocusState private var isSearchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// v1.0.50：从隧道 App 回到前台时复检网关（用户点了「跳转」出去再回来）
    @Environment(\.scenePhase) private var scenePhase

    // 底部卡片三档
    @State private var dockPosition: DockPosition = .medium
    @State private var dockDrag: CGFloat = 0
    @GestureState private var isDockDragging = false
    @State private var dockContentHeight: CGFloat = 240
    @State private var compactHeaderHeight: CGFloat = 0
    @State private var bottomDockHeight: CGFloat = 0

    // 地图相机（WrapPin 的 mapControls 需要实时朝向 / 距离 / 中心点）
    @State private var mapHeading: Double = 0
    @State private var mapDistance: CLLocationDistance = 2000
    @State private var mapCenter: CLLocationCoordinate2D?
    /// 精确选点：地图中心十字准星对准哪里就选哪里
    @State private var isPreciselyPicking = false
    /// 顶部错误条被手动收起的那一条（同一句话不再重复弹）
    @State private var dismissedError: String?

    private enum DockPosition: Int {
        case collapsed, medium, expanded
    }

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                mapLayer
                // 精确选点时整屏只留「取消 / 准星 / 确认选点」（对齐 WrapPin：
                // 顶部搜索、右侧控件列、底部卡片全部让位）
                if !isPreciselyPicking {
                    topOverlay(availableHeight: geometry.size.height)
                }
                precisionOverlay
                if !isPreciselyPicking {
                    mapControls(availableHeight: geometry.size.height)
                    bottomDock(availableHeight: geometry.size.height)
                }
                crashRecoveryOverlay
            }
        }
        .sheet(isPresented: $vm.showPairingSheet) { PairingSheet(vm: vm) }
        .sheet(isPresented: $vm.showSavedPlaces) { SavedPlacesSheet(vm: vm) }
        .sheet(isPresented: $vm.showSettings) {
            NavigationStack {
                SettingsScreen(vm: vm)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { vm.showSettings = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $vm.showStatusSheet) { statusSheet }
        .sheet(isPresented: $vm.showLoopbackPrompt) { loopbackPromptSheet }
        // v1.0.51：上游图2「现在可以重新开启蜂窝网络」
        .sheet(isPresented: $vm.showTunnelSuccess) { tunnelSuccessSheet }
        .onChange(of: vm.session.state) { _, newState in
            // v1.0.49：失败且线索指向回环通道时，弹「请打开回环 VPN」面板
            if case .failed(let message) = newState {
                Task { await vm.noteLoopbackFailure(message) }
                return
            }
            // 离开失败态就允许下一次错误重新弹条
            dismissedError = nil
        }
        // 宿主是 UIKit，scenePhase 常常一直是 .active（不变化就不触发 onChange），
        // 所以真正管用的是这条 didBecomeActive —— 从隧道 App 回来必发。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await vm.afterReturnFromTunnel() }
        }
        .onChange(of: scenePhase) { _, phase in
            // v1.0.50：用户被跳到隧道 App 再回来，回前台时复检
            guard phase == .active else { return }
            Task { await vm.afterReturnFromTunnel() }
        }
    }

    // MARK: 地图

    private var mapLayer: some View {
        MapReader { proxy in
            Map(position: $vm.camera) {
                UserAnnotation()

                // 多条候选路线同时画出来，选中的那条加粗高亮（对齐 WrapPin 的路线预览）
                ForEach(Array(vm.previewPaths.enumerated()), id: \.offset) { index, path in
                    MapPolyline(coordinates: path.simplified().map { $0.clCoordinate })
                        .stroke(
                            Color.accentColor.opacity(index == vm.selectedRouteIndex ? 0.9 : 0.35),
                            style: StrokeStyle(lineWidth: index == vm.selectedRouteIndex ? 5 : 3.5,
                                               lineCap: .round,
                                               lineJoin: .round)
                        )
                }

                ForEach(Array(vm.routePoints.enumerated()), id: \.element.id) { index, point in
                    Annotation("\(index + 1)", coordinate: point.place.coordinate.clCoordinate) {
                        Text("\(index + 1)")
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.orange, in: Circle())
                    }
                }

                if let selected = vm.selectedPlace {
                    Marker(selected.displayTitle, coordinate: selected.coordinate.clCoordinate)
                        .tint(.blue)
                }

                if let current = vm.session.current {
                    Annotation("模拟位置", coordinate: current.clCoordinate) {
                        simulatedGlyph
                    }
                }
            }
            .mapStyle(vm.mapStyle)
            .onMapCameraChange(frequency: .onEnd) { context in
                mapHeading = context.camera.heading
                mapDistance = context.camera.distance
                mapCenter = context.camera.centerCoordinate
            }
            .onTapGesture { location in
                if isPreciselyPicking { return }
                if isSearchFocused {
                    isSearchFocused = false
                    return
                }
                guard let coordinate = proxy.convert(location, from: .local) else { return }
                // 同时预览了多条候选时，点地图优先「换路线」，而不是又加一个点
                if vm.showRoutePanel,
                   vm.previewPaths.count > 1,
                   let index = nearestPreviewRoute(to: coordinate) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                        vm.selectRoute(at: index)
                    }
                    return
                }
                // 路线模式下点地图 = 追加一个路线点（起点 / 途经 / 终点）
                if vm.showRoutePanel {
                    routePicking = false
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        vm.addRoutePoint(at: coordinate)
                    }
                    return
                }
                showSearchResults = false
                vm.pickOnMap(coordinate)
                // v1.0.41：报错之后卡片可能停在收起档，用户再点地图会以为「弹窗没了」。
                // 每次选点都把底部卡片拉回中档，保证「选完就能看到开始按钮」。
                if dockPosition == .collapsed {
                    setDockPosition(.medium, animated: true)
                }
            }
            .ignoresSafeArea()
        }
    }

    /// 模拟位置：绿色圆点 + 光晕（WrapPin 的 SimulatedLocationMarker）。
    private var simulatedGlyph: some View {
        ZStack {
            Circle()
                .fill(Color(red: 0.14, green: 0.62, blue: 0.42).opacity(0.18))
                .frame(width: 44, height: 44)
            Circle()
                .fill(Color(red: 0.14, green: 0.62, blue: 0.42))
                .frame(width: 16, height: 16)
                .overlay(Circle().stroke(.white, lineWidth: 2.5))
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
        }
    }

    // MARK: 顶部

    private func topOverlay(availableHeight: CGFloat) -> some View {
        let maxHeight = WarpPinLayoutMetrics.compactHeaderMaxHeight(
            availableHeight: availableHeight,
            isSearching: isSearchFocused || showSearchResults
        )
        return VStack(spacing: 0) {
            MapPanelViewport(maximumHeight: maxHeight) {
                VStack(spacing: 10) {
                    if vm.showRoutePanel {
                        routeTopBar
                    } else {
                        searchBar
                        if showSearchResults, !vm.results.isEmpty {
                            resultsCard
                        }
                        statusRow
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, vm.showRoutePanel ? 4 : 10)
            }
            .readHeight { compactHeaderHeight = $0 }
            .frame(maxWidth: 592)
            .frame(maxWidth: .infinity, alignment: .top)

            // 对齐 WrapPin 的 sessionOverlays：失败时在顶部飘一条玻璃错误条，
            // 不用点开「连接状态」也能看到原因。
            if let message = errorBannerMessage {
                errorBanner(message)
                    .padding(.top, 8)
            }

            // 对齐 WrapPin 的 backgroundWarning：模拟中但后台续跑没准备好时提醒一次
            if showsBackgroundWarning {
                backgroundWarningCard
                    .padding(.top, 8)
            }

            Spacer(minLength: 0)
        }
    }

    private var showsBackgroundWarning: Bool {
        guard vm.session.state.isActive else { return false }
        return !vm.keepAliveEnabled || !vm.session.canKeepAliveInBackground
    }

    private var backgroundWarningCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 4) {
                Text("退到后台后模拟可能中断")
                    .font(.footnote.weight(.semibold))
                Text("前台仍会继续模拟。想锁屏后继续跑，请在设置里打开「后台保持」，并允许定位权限。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("去设置") { vm.showSettings = true }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)
                .frame(minHeight: 28)
        }
        .padding(14)
        .liquidGlassSurface(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: .orange
        )
        .frame(maxWidth: 592)
        .padding(.horizontal, 16)
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }

    private var errorBannerMessage: String? {
        guard case .failed(let message) = vm.session.state else { return nil }
        guard message != dismissedError else { return nil }
        return message
    }

    private func errorBanner(_ message: String) -> some View {
        // v1.0.41：以前整段错误直接铺在 Text 里，链路失败的文案能有二三十行 ——
        // 顶部条一口气长到半屏，底部卡片的测量高度跟着暴涨，右下角那列浮动按钮
        // 被 padding 顶到屏幕外（截图里就是「按钮飞走了」）。
        // 现在标题固定一行，正文限高 + 内部滚动，再长也不会改变整页布局。
        let title = message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? message
        let detail = message.contains("\n")
            ? String(message.dropFirst(title.count + 1))
            : ""

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.orange)
                    .padding(.top, 1)

                Text(title)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(2)

                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        dismissedError = message
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起错误提示")
            }

            if !detail.isEmpty {
                ScrollView {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 2)
                }
                .frame(maxHeight: 132)
                .scrollIndicators(.visible)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(14)
        .liquidGlassSurface(
            in: RoundedRectangle(cornerRadius: 18, style: .continuous),
            tint: .orange
        )
        .frame(maxWidth: 592)
        .padding(.horizontal, 16)
        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
        .accessibilityElement(children: .contain)
    }

    private var searchBar: some View {
        MapSearchBar(
            query: Binding(
                get: { vm.searchText },
                set: { newValue in
                    vm.searchText = newValue
                    if newValue.isEmpty { showSearchResults = false }
                }
            ),
            isFocused: $isSearchFocused,
            isSearching: vm.isSearching,
            isOverseasSearch: vm.scope == .overseas,
            onToggleOverseasSearch: {
                vm.scope = vm.scope == .overseas ? .domestic : .overseas
                vm.persistPreferences()
            },
            onSubmit: {
                showSearchResults = true
                Task { await vm.runSearch() }
            },
            onClear: {
                vm.searchText = ""
                vm.results = []
                showSearchResults = false
            }
        )
    }

    /// 状态胶囊 + 三个圆按钮（路线 / 收藏 / 设置）。
    private var statusRow: some View {
        HStack(spacing: 8) {
            Button {
                vm.showStatusSheet = true
                Task { await vm.runConnectionCheck() }
            } label: {
                ConnectionBadge(state: vm.session.state, isPaired: vm.pairingRecord != nil)
            }
            .wrapPinGlassButtonStyle()

            Spacer(minLength: 0)

            mapCircleButton(icon: "point.topleft.down.to.point.bottomright.curvepath") {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    vm.showRoutePanel = true
                }
            }
            mapCircleButton(icon: "tray.full") { vm.showSavedPlaces = true }
            mapCircleButton(icon: "gearshape") { vm.showSettings = true }
        }
    }

    private func mapCircleButton(
        icon: String,
        tint: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .liquidGlassControl(in: Circle())
        }
        .wrapPinGlassButtonStyle()
    }

    private var resultsCard: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.results) { place in
                    Button {
                        selectFromResults(place)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.displayTitle).font(.subheadline.weight(.medium))
                            if !place.detail.isEmpty {
                                Text(place.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    Divider()
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(maxHeight: 220)
        .liquidGlassSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func selectFromResults(_ place: Place) {
        vm.selectedPlace = place
        vm.camera = .region(MKCoordinateRegion(center: place.coordinate.clCoordinate,
                                               latitudinalMeters: 2000,
                                               longitudinalMeters: 2000))
        showSearchResults = false
        isSearchFocused = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            dockPosition = .medium
        }
    }

    // MARK: 路线模式顶栏

    private var routeTopBar: some View {
        HStack(spacing: 10) {
            mapCircleButton(icon: "chevron.left") {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    vm.showRoutePanel = false
                    routePicking = false
                }
            }

            Spacer(minLength: 0)

            Text("自定义路线")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .frame(height: 40)
                .liquidGlassSurface(in: Capsule())

            Spacer(minLength: 0)

            Color.clear.frame(width: 44, height: 44)
        }
    }

    // MARK: 右侧地图控件
    //
    // 对齐 WrapPin 的 mapControls：右下角一列 44×44 玻璃圆按钮，
    // 按状态决定出现哪几颗（精确选点 / 查看模拟目标 / 指南针 / 回到我的位置）。

    private func mapControls(availableHeight: CGFloat) -> some View {
        // v1.0.41：底部卡片一旦测出异常高度（错误文案很长时会发生），
        // 这里 `bottomDockHeight + 10` 的 padding 会把整列按钮顶到屏幕外。
        // 给一个上限：最多让出半屏多一点，按钮永远留在可见区域。
        let clearance = min(bottomDockHeight, availableHeight * 0.5)
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack {
                Spacer(minLength: 0)
                VStack(spacing: 10) {
                    if canPickPrecisely {
                        mapControl("精确选点", symbol: "scope") { beginPrecisionSelection() }
                    }
                    if let current = vm.session.current {
                        mapControl("查看模拟位置", symbol: "location.circle.fill") {
                            centerMap(on: current.clCoordinate, meters: 1200)
                        }
                    }
                    if shouldShowMapCompass {
                        compassButton
                    }
                    if shouldShowRealLocation {
                        mapControl("回到我的位置", symbol: "location.fill", tint: .blue) {
                            vm.recenterOnUserLocation()
                        }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                    }
                }
                .animation(
                    reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
                    value: isPreciselyPicking
                )
                .animation(
                    reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82),
                    value: shouldShowRealLocation
                )
            }
            .padding(.trailing, 16)
            .padding(.bottom, clearance + 10)
        }
    }

    private func mapControl(
        _ title: String,
        symbol: String,
        tint: Color = .primary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .liquidGlassControl(in: Circle())
        }
        .wrapPinGlassButtonStyle()
        .accessibilityLabel(title)
    }

    private var compassButton: some View {
        Button {
            resetMapHeading()
        } label: {
            CompassRoseDial()
                .rotationEffect(.degrees(-mapHeading))
                .frame(width: 44, height: 44)
                .liquidGlassControl(in: Circle())
        }
        .wrapPinGlassButtonStyle()
        .accessibilityLabel("回到正北")
    }

    /// 对齐 WrapPin 的 `shouldShowRealLocation`：已经在模拟（定点 / 路线 / 暂停）
    /// 或者正在恢复真实位置时，不显示「回到我的位置」——
    /// 这时候屏幕上的绿点才是用户关心的目标，这颗按钮只会把人从模拟点带走。
    /// 一旦「停止并恢复」，状态回到 idle / failed，按钮自动回来。
    private var shouldShowRealLocation: Bool {
        switch vm.session.state {
        case .fixed, .route, .paused, .restoring:
            return false
        case .idle, .preparing, .failed:
            return true
        }
    }

    private var shouldShowMapCompass: Bool {
        let remainder = mapHeading.truncatingRemainder(dividingBy: 360)
        let normalised = remainder >= 0 ? remainder : remainder + 360
        return min(normalised, 360 - normalised) > 1
    }

    private func resetMapHeading() {
        guard let center = mapCenter else { return }
        let northUp = MapCamera(centerCoordinate: center, distance: mapDistance, heading: 0)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            vm.camera = .camera(northUp)
        }
    }

    private func centerMap(on coordinate: CLLocationCoordinate2D, meters: CLLocationDistance) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            vm.camera = .region(
                MKCoordinateRegion(center: coordinate,
                                   latitudinalMeters: meters,
                                   longitudinalMeters: meters)
            )
        }
    }

    // MARK: 候选路线

    /// 把点击位置换算成「大约一个手指宽度」的容差，找出离点击最近的那条候选路线。
    /// 容差跟当前缩放联动：地图拉远时同样的屏幕距离对应更大的米数。
    private func nearestPreviewRoute(to coordinate: CLLocationCoordinate2D) -> Int? {
        let tap = SimCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude, mode: .wgs84)
        let tolerance = max(60, mapDistance / 380 * 26)
        var best: (index: Int, distance: Double)?
        for (index, path) in vm.previewPaths.enumerated() where index != vm.selectedRouteIndex {
            for vertex in path.simplified(limit: 240) {
                let distance = GeoMath.distance(from: tap, to: vertex)
                if distance < (best?.distance ?? .greatestFiniteMagnitude) {
                    best = (index, distance)
                }
            }
        }
        guard let best, best.distance <= tolerance else { return nil }
        return best.index
    }

    // MARK: 精确选点

    private var canPickPrecisely: Bool {
        !isPreciselyPicking
            && !vm.showRoutePanel
            && !vm.isSearching
            && !vm.session.state.isBusy
            && !isSearchFocused
    }

    private func beginPrecisionSelection() {
        guard canPickPrecisely else { return }
        isSearchFocused = false
        showSearchResults = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            isPreciselyPicking = true
        }
    }

    private func confirmPrecisionSelection() {
        guard let coordinate = mapCenter ?? vm.camera.region?.center else { return }
        isPreciselyPicking = false
        showSearchResults = false
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            vm.pickOnMap(coordinate)
            dockPosition = .medium
        }
    }

    @ViewBuilder
    private var precisionOverlay: some View {
        if isPreciselyPicking {
            ZStack {
                // 左上：取消
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Button {
                            cancelPrecisionSelection()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                Text("取消")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .frame(height: 40)
                            .liquidGlassControl(in: Capsule())
                        }
                        .wrapPinGlassButtonStyle()
                        .accessibilityLabel("取消精确选点")
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    Spacer(minLength: 0)
                }

                // 屏幕正中：准星。拖动地图时它不动，所以「相机中心」就是选中的点。
                PrecisionCrosshair()
                    .allowsHitTesting(false)

                // 右下：确认选点
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Button {
                            confirmPrecisionSelection()
                        } label: {
                            Text("确认选点")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(canConfirmPrecision ? Color.primary : Color.secondary)
                                .padding(.horizontal, 24)
                                .frame(height: 46)
                                .liquidGlassControl(in: Capsule())
                        }
                        .wrapPinGlassButtonStyle()
                        .disabled(!canConfirmPrecision)
                        .accessibilityLabel("确认选点")
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 24)
                }
            }
            .transition(.opacity)
        }
    }

    private var canConfirmPrecision: Bool {
        mapCenter != nil || vm.camera.region != nil
    }

    private func cancelPrecisionSelection() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            isPreciselyPicking = false
        }
    }

    // MARK: 底部卡片

    private func bottomDock(availableHeight: CGFloat) -> some View {
        let hasContent = vm.selectedPlace != nil && !vm.showRoutePanel
        // v1.0.41：卡片内容高度是「量出来的」，错误文案很长时会被量成几百点，
        // 于是全屏档直接顶到整屏 —— 地图几乎看不见，右侧浮动按钮也被顶出去。
        // 这里给内容高度一个上限（屏幕的 55%），超出的部分交给卡片内部滚动。
        let contentLimit = max(240, availableHeight * 0.55)
        let heights = WarpPinLayoutMetrics.dockHeights(
            availableHeight: availableHeight,
            topClearance: compactHeaderHeight + 8,
            mapControlsHeight: 54,
            compactContentHeight: 176,
            expandedContentHeight: min(max(dockContentHeight, 240), contentLimit),
            warningSpace: 0,
            pinsLocationHeader: false
        )
        let maximum = max(200, availableHeight - 8)
        let height = DockDetentPhysics.rubberBandedHeight(
            raw: heights[dockPosition.rawValue] - dockDrag,
            minimum: heights[0],
            maximum: maximum
        )
        let collapsed = Binding(
            get: { dockPosition == .collapsed },
            set: { setDockPosition($0 ? .collapsed : .medium, animated: true) }
        )

        return VStack(spacing: 0) {
            if vm.showRoutePanel {
                if routePicking { routePickingHint }
                RoutePanel(vm: vm) {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                        routePicking = true
                    }
                } onClose: {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                        vm.showRoutePanel = false
                        routePicking = false
                    }
                }
            } else if hasContent {
                handle(for: heights)
                ScrollView {
                    selectionCard(detailsCollapsed: collapsed)
                        .environment(\.isEmbeddedMapPanel, true)
                        .fixedSize(horizontal: false, vertical: true)
                        .readHeight { dockContentHeight = $0 }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            } else {
                Button {
                    isSearchFocused = true
                } label: {
                    selectionCard(detailsCollapsed: .constant(true))
                        .environment(\.isEmbeddedMapPanel, true)
                }
                .buttonStyle(TactilePressButtonStyle(pressedScale: 0.98))
            }
        }
        .frame(height: dockFrameHeight(hasContent: hasContent, height: height), alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 32, style: .continuous))
        .background {
            // 路线面板自己带玻璃底，这里不要再叠一层
            if !vm.showRoutePanel {
                MapFloatingPanelBackground(isExpanded: dockPosition == .expanded)
            }
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.86), value: hasContent)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: 600)
        .readHeight { bottomDockHeight = $0 }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    private func dockFrameHeight(hasContent: Bool, height: CGFloat) -> CGFloat? {
        if vm.showRoutePanel { return nil }
        return hasContent ? height : nil
    }

    private func handle(for heights: [CGFloat]) -> some View {
        Capsule()
            .fill(.secondary.opacity(0.45))
            .frame(width: 38, height: 5)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture {
                let next: DockPosition = dockPosition == .collapsed ? .medium : .collapsed
                setDockPosition(next, animated: true)
            }
            .gesture(dockDragGesture(heights: heights))
            .accessibilityElement()
            .accessibilityLabel("面板把手")
    }

    private func dockDragGesture(heights: [CGFloat]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($isDockDragging) { _, state, _ in state = true }
            .onChanged { value in
                if abs(value.translation.height) >= abs(value.translation.width) * 0.7 {
                    dockDrag = value.translation.height
                }
            }
            .onEnded { value in
                let nextIndex = DockDetentPhysics.targetDetentIndex(
                    currentIndex: dockPosition.rawValue,
                    heights: heights,
                    translation: value.translation.height,
                    predictedTranslation: value.predictedEndTranslation.height
                )
                setDockPosition(DockPosition(rawValue: nextIndex) ?? .medium, animated: true)
            }
    }

    private func setDockPosition(_ position: DockPosition, animated: Bool = false) {
        let update = {
            dockDrag = 0
            dockPosition = position
        }
        if animated {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.86), update)
        } else {
            update()
        }
    }

    private func selectionCard(detailsCollapsed: Binding<Bool>) -> some View {
        LocationSelectionCard(
            location: vm.selectedPlace,
            isFavourite: vm.isFavourite(vm.selectedPlace),
            isResolvingAddress: false,
            isPaired: vm.pairingRecord != nil,
            state: vm.session.state,
            activePlaceName: vm.activePlaceName,
            isActiveTarget: vm.session.state.isActive && !vm.isSimulatingSelection,
            coordinateMode: vm.coordinateMode,
            // v1.0.41：这里以前塞的是 session.lastError —— 于是顶部提示条刚说完的
            // 那一大段链路错误，会在卡片底部用红字再抄一遍，还跟着卡片高度一起把
            // 布局撑坏。卡片只保留「路线预览失败」这种它自己的错。
            routeError: vm.routeError,
            isCollapsed: detailsCollapsed,
            onCoordinateModeChange: { vm.applyCoordinateMode($0) },
            onToggleFavourite: { _ = vm.toggleFavourite() },
            onClearSelection: {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.86)) {
                    vm.clearSelection()
                }
            },
            onPreviewRoute: { vm.previewRoute($0) },
            onStart: {
                Task {
                    if vm.session.state.isActive {
                        vm.moveActiveSessionToSelection()
                    } else {
                        await vm.startFixedAtSelection()
                    }
                }
            },
            onStop: {
                Task { await vm.stopAndRestore() }
            }
        )
    }

    // v1.0.45：收藏的读写与「是否已收藏」都收到 ViewModel 里了。
    // 原来这两个私有函数直接调 FavouritesStore，而它是纯文件读写、不发通知 ——
    // 点爱心只改磁盘上的 JSON，SwiftUI 什么都不知道，图标自然不刷新。

    private var routePickingHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 13))
                .foregroundStyle(.blue)
            Text("轻点地图添加路线点")
                .font(.system(size: 13))
            Spacer(minLength: 0)
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { routePicking = false }
            } label: {
                Text("收起")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(TactilePressButtonStyle(pressedScale: 0.94))
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .liquidGlassSurface(in: Capsule())
        .padding(.bottom, 8)
    }

    // MARK: 上次模拟没正常结束（崩溃恢复）

    /// 对齐 WrapPin 的 SessionRecoveryView：上次死在会话里时，底部弹卡问「恢复真实位置 / 继续」。
    @ViewBuilder
    private var crashRecoveryOverlay: some View {
        if let crash = vm.previousCrash {
            ZStack {
                Color.black.opacity(0.34)
                    .ignoresSafeArea()
                    .onTapGesture { vm.dismissCrashRecovery() }

                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    crashRecoveryCard(crash: crash)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
            }
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
        }
    }

    private func crashRecoveryCard(crash: String) -> some View {
        VStack(spacing: 16) {
            Capsule()
                .fill(.secondary.opacity(0.45))
                .frame(width: 38, height: 5)

            VStack(spacing: 8) {
                Text("上次模拟没有正常结束")
                    .font(.headline)

                Text(crash)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)

                if let target = vm.lastTarget {
                    Label("上次位置：\(target.displayTitle)", systemImage: "mappin.and.ellipse")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.blue)
                        .lineLimit(1)
                }
            }

            VStack(spacing: 10) {
                Button {
                    Task {
                        await vm.stopAndRestore()
                        vm.previousCrash = nil
                    }
                } label: {
                    Label("恢复真实位置", systemImage: "location.slash.fill")
                        .frame(maxWidth: .infinity)
                }
                .wrapPinPrimaryButton(tint: .red)

                if vm.lastTarget != nil {
                    Button {
                        Task {
                            await vm.resumeLastTarget()
                            vm.previousCrash = nil
                        }
                    } label: {
                        Label("继续上次位置", systemImage: "play.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .wrapPinSecondaryButton(tint: .blue)
                }

                Button("已经恢复了") { vm.dismissCrashRecovery() }
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 32)
            }
        }
        .padding(20)
        .liquidGlassSurface(
            in: RoundedRectangle(cornerRadius: 34, style: .continuous),
            prominentShadow: true
        )
        .frame(maxWidth: 520)
    }

    // MARK: 回环 VPN 提示

    /// 宿主「回环 VPN · LocalDevVPN」没开时的提示面板（v1.0.49 恢复，v1.0.50 加隧道跳转）。
    ///
    /// v1.0.35 有过这块，v1.0.41 把「回环通道体检」整段删掉时一起没了 ——
    /// 之后用户点开始模拟只会看到顶部一条「三个地址都试过了」的红字，
    /// 不知道该去宿主里把那个开关打开。这里只恢复**提示**，不恢复
    /// 「启动回环通道」（那套要拉起宿主扩展，失败时会 abort 宿主，已确认不可用）。
    ///
    /// v1.0.50 按上游三张图补了三种状态：
    ///   1. 蜂窝网络：标题「请暂时关闭蜂窝网络」，会话失败时已自动跳到所选隧道 App；
    ///   2. 跳过去回来仍不通：面板留着，让用户先关蜂窝再重试；
    ///   3. scheme 打不开：「无法打开所选隧道应用…」红字 + 「安装 <App>」。
    private var loopbackPromptSheet: some View {
        ScrollView {
            VStack(spacing: 0) {
                Capsule()
                    .fill(.secondary.opacity(0.45))
                    .frame(width: 38, height: 5)
                    .padding(.top, 8)

                Spacer(minLength: 16)

                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 1.0),
                                                    Color(red: 0.20, green: 0.40, blue: 0.95)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                        .frame(width: 72, height: 72)
                    Image(systemName: vm.isOnCellular ? "antenna.radiowaves.left.and.right" : "network")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text(vm.isOnCellular ? "请暂时关闭蜂窝网络" : "需要打开回环 VPN")
                    .font(.system(size: 21, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .padding(.top, 16)

                Text(loopbackPromptDetail)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 26)
                    .padding(.top, 10)
                    .fixedSize(horizontal: false, vertical: true)

                // 图3：跳不起来时的红字（上游原文）
                if let error = vm.tunnelJumpError {
                    Text(error)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 26)
                        .padding(.top, 12)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }

                HStack(spacing: 8) {
                    if vm.isCheckingLoopback {
                        ProgressView().scaleEffect(0.8)
                    } else {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 12))
                    }
                    Text(vm.loopbackProbeText.isEmpty ? "尚未检测" : vm.loopbackProbeText)
                        .font(.system(size: 12.5, weight: .medium))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background(Color.primary.opacity(0.07), in: Capsule())
                .padding(.horizontal, 22)
                .padding(.top, 18)

                // 端口被 RST（拒绝连接）= 隧道根本没连上，不是端口填错 —— 这点必须说明，
                // 否则用户会以为是插件探测端口不对，反复点「重新检查」。
                if vm.loopbackProbeText.contains("拒绝连接") {
                    Text("端口被拒绝说明隧道还没建立：请在 \(vm.tunnelJumpApp.title) 里点「连接 / 开启」，"
                         + "看到状态变成已连接后再回到 Gnoix，插件会自动复检。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 16)

                VStack(spacing: 10) {
                    Button {
                        Task { await vm.retryLoopbackGateway() }
                    } label: {
                        Text(vm.isCheckingLoopback ? "正在检测…" : "重新检查")
                            .frame(maxWidth: .infinity)
                    }
                    .wrapPinPrimaryButton(tint: .blue)
                    .disabled(vm.isCheckingLoopback)

                    // 手动再跳一次（蜂窝场景第一次已经自动跳过了）
                    Button {
                        Task { await vm.openTunnelApp() }
                    } label: {
                        Text("打开 \(vm.tunnelJumpApp.title)").frame(maxWidth: .infinity)
                    }
                    .wrapPinSecondaryButton()

                    // 图3：只有真的打不开才出现「安装 X」
                    if vm.tunnelJumpError != nil {
                        Button {
                            vm.installTunnelApp()
                        } label: {
                            Text("安装 \(vm.tunnelJumpApp.title)").frame(maxWidth: .infinity)
                        }
                        .wrapPinSecondaryButton(tint: .blue)
                    }

                    Button {
                        openSystemVPNSettings()
                    } label: {
                        Text("打开系统 VPN 设置").frame(maxWidth: .infinity)
                    }
                    .wrapPinSecondaryButton()

                    Button("先关掉") { vm.showLoopbackPrompt = false }
                        .buttonStyle(.plain)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 32)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: vm.tunnelJumpError)
        }
        .presentationDetents([.medium, .large])
    }

    /// 面板正文：蜂窝（图2）与 Wi-Fi 两种说法，都点名用户选的那个隧道 App。
    private var loopbackPromptDetail: String {
        let gateway = TunnelController.loopbackGateway
        let app = vm.tunnelJumpApp.title
        if vm.isOnCellular {
            return "插件要经 \(gateway) 访问本机 iPhone 的 62078 / 49152 端口，蜂窝网络下通常连不通。\n"
                + "请暂时关闭蜂窝网络并连上 Wi-Fi，再在 \(app) 里建立隧道，回到 Gnoix 后点「重新检查」。"
        }
        return "插件要经 \(gateway) 访问本机 iPhone 的 62078 / 49152 端口。\n"
            + "请在 Gnoix 里打开「回环 VPN · LocalDevVPN」开关，或在 \(app) 里建立隧道，"
            + "等握手完成后再点「重新检查」。"
    }

    /// v1.0.51：蜂窝下从隧道 App 回来、会话真连上了 —— 上游图2 那张成功页。
    /// 文案一比一照抄上游：标题「现在可以重新开启蜂窝网络」，正文说明模拟定位会保持。
    private var tunnelSuccessSheet: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.secondary.opacity(0.45))
                .frame(width: 38, height: 5)
                .padding(.top, 8)

            Spacer(minLength: 18)

            ZStack {
                Circle()
                    .fill(
                        LinearGradient(colors: [Color(red: 0.42, green: 0.85, blue: 0.62),
                                                Color(red: 0.20, green: 0.72, blue: 0.50)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 78, height: 78)
                Image(systemName: "checkmark")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text("现在可以重新开启蜂窝网络")
                .font(.system(size: 21, weight: .semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 18)
                .padding(.horizontal, 22)

            Text("安全定位会话已就绪。现在可以恢复蜂窝网络，模拟定位会继续保持。")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
                .padding(.top, 10)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Image(systemName: "location.fill")
                    .font(.system(size: 13, weight: .semibold))
                Text("模拟定位已启用")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(Color(red: 0.16, green: 0.72, blue: 0.44))
            .padding(.top, 20)

            Spacer(minLength: 22)

            Button {
                vm.showTunnelSuccess = false
            } label: {
                Text("完成")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 132, height: 44)
                    .background(Color.accentColor, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 22)
        }
        .presentationDetents([.medium])
    }

    private func openSystemVPNSettings() {
        // 插件不能直接拉起宿主的「回环 VPN」页，只能把用户送到系统 VPN 列表
        for text in ["App-prefs:root=General&path=VPN", UIApplication.openSettingsURLString] {
            guard let url = URL(string: text) else { continue }
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            return
        }
    }

    // MARK: 连接状态

    /// 「已就绪」点开后的面板：配对文件入口 + 诊断日志 + 上次连接的步骤轨迹。
    private var statusSheet: some View {
        NavigationStack {
            List {
                if let crash = vm.previousCrash {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("上次连接中途退出", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.red)
                            Text(crash)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // v1.0.41：原来的「回环通道体检」整段删掉 —— 宿主回环 VPN 那条路
                // 在真机上整层是假的（隧道合成 SYN-ACK），插件现在直接连 127.0.0.1。
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 14) {
                            Button(vm.isCheckingConnection ? "体检中…" : "重连") {
                                Task { await vm.retryConnect() }
                            }
                            .disabled(vm.isCheckingConnection)
                            if !vm.progressText.isEmpty {
                                Text(vm.progressText)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .font(.system(size: 12, weight: .medium))
                        .buttonStyle(.borderless)
                        Text("插件与设备是同一台机器。连设备广播的 RSD 端口时按顺序试：宿主回环 VPN（10.7.0.1）→ 本机回环 127.0.0.1 → 设备局域网地址。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    LabeledContent("网络环境", value: vm.isOnCellular ? "蜂窝网络" : "Wi-Fi 局域网")
                } header: {
                    Text("连接地址")
                }

                Section("配对文件") {
                    if let record = vm.pairingRecord {
                        LabeledContent("设备标识", value: record.summary)
                    } else {
                        LabeledContent("状态", value: "未导入")
                    }
                    Button {
                        vm.showStatusSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            vm.showPairingSheet = true
                        }
                    } label: {
                        Label(vm.pairingRecord == nil ? "导入配对文件" : "更换配对文件",
                              systemImage: "link")
                    }
                }

                Section {
                    Text(vm.diagnostics.isEmpty ? "正在检查…" : vm.diagnostics)
                        .font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled)
                } header: {
                    HStack(spacing: 12) {
                        Text("诊断日志")
                        Spacer(minLength: 0)
                        Button("导出") { exportDiagnosticReport() }
                            .font(.system(size: 12))
                            .buttonStyle(.borderless)
                        Button("复制") { copyDiagnosticReport() }
                            .font(.system(size: 12))
                            .buttonStyle(.borderless)
                        Button("清空") {
                            TraceLog.clear()
                            vm.previousCrash = nil
                        }
                        .font(.system(size: 12))
                        .buttonStyle(.borderless)
                    }
                }

                Section("连接步骤轨迹") {
                    Text(TraceLog.text)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("连接状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await vm.runConnectionCheck() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(vm.isCheckingConnection)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { exportDiagnosticReport() } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("导出诊断 TXT")
                    Button("完成") { vm.showStatusSheet = false }
                }
            }
        }
    }

    /// 右上角导出图标与诊断日志右侧「导出」共用：先刷新一次实时定位再分享 TXT。
    private func exportDiagnosticReport() {
        Task {
            _ = await vm.userLocation.refreshOnce()
            ReportExporter.share(Self.diagnosticReport(vm: vm))
        }
    }

    private func copyDiagnosticReport() {
        Task {
            _ = await vm.userLocation.refreshOnce()
            UIPasteboard.general.string = Self.diagnosticReport(vm: vm)
        }
    }

    // MARK: 诊断报告

    /// 「复制」与「导出 TXT」共用同一份内容，保证贴出来的和导出的完全一致。
    static func diagnosticReport(vm: WrapPinViewModel) -> String {
        let stamp = DateFormatter().then { $0.dateFormat = "yyyy-MM-dd HH:mm:ss" }
            .string(from: Date())
        let hostVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let hostBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let hostId = Bundle.main.bundleIdentifier ?? "-"

        var lines: [String] = [
            "WrapPinLocation 诊断报告",
            "导出时间：\(stamp)",
            "宿主：\(hostId) \(hostVersion)(\(hostBuild))",
            "配对文件：\(vm.pairingRecord?.summary ?? "未导入")",
            "会话状态：\(vm.session.state.label)"
        ]
        lines.append("链路地址：回环 VPN 10.7.0.1（优先）→ 本机回环 127.0.0.1 → 设备局域网地址")
        if let crash = vm.previousCrash {
            lines.append("上次连接中途退出：\(crash)")
        }
        if let error = vm.session.lastError {
            lines.append("最近错误：\(error)")
        }
        lines.append("")
        lines.append("=== 诊断日志 ===")
        lines.append(vm.diagnostics.isEmpty ? "（未生成）" : vm.diagnostics)
        lines.append("")
        lines.append("=== 连接步骤轨迹 ===")
        lines.append(TraceLog.text)
        lines.append("")
        return lines.joined(separator: "\n")
    }
}

// MARK: - 指南针

/// WrapPin 的 CompassRoseDial：34×34 的罗盘面，整颗随地图朝向反向旋转。
private struct CompassRoseDial: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(.primary.opacity(0.06))

            Circle()
                .strokeBorder(.primary.opacity(0.28), lineWidth: 0.8)

            Text("N")
                .foregroundStyle(.red)
                .offset(y: -10.5)

            Text("E")
                .offset(x: 10.5)

            Text("S")
                .offset(y: 10.5)

            Text("W")
                .offset(x: -10.5)

            Circle()
                .fill(.primary.opacity(0.65))
                .frame(width: 3, height: 3)
        }
        .font(.system(size: 7.5, weight: .bold, design: .rounded))
        .foregroundStyle(.primary.opacity(0.78))
        .frame(width: 34, height: 34)
    }
}

private extension DateFormatter {
    func then(_ configure: (DateFormatter) -> Void) -> DateFormatter {
        configure(self)
        return self
    }
}

// MARK: - 一键导出 TXT

/// 把诊断报告写成 `.txt` 并交给系统分享面板：
/// 用户可直接「存储到文件」、AirDrop、发微信，文件里包含完整服务清单（85 项）。
private enum ReportExporter {

    @MainActor
    static func share(_ text: String) {
        let stamp = DateFormatter().then { $0.dateFormat = "yyyyMMdd_HHmmss" }
            .string(from: Date())
        let filename = "WrapPinLocation_诊断_\(stamp).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            // 写临时文件失败时退回剪贴板，至少不丢日志
            UIPasteboard.general.string = text
            return
        }

        guard let presenter = topViewController() else {
            UIPasteboard.general.string = text
            return
        }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        activity.excludedActivityTypes = [.assignToContact, .addToReadingList]
        if let popover = activity.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                        y: presenter.view.bounds.midY,
                                        width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(activity, animated: true)
    }

    /// 从当前 keyWindow 的 root 一路找到最顶层的已 present 控制器。
    /// 连接状态本身是 sheet，所以必须往上找，否则分享面板会被 sheet 吞掉。
    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        guard let root = windows.first(where: { $0.isKeyWindow })?.rootViewController ?? windows.first?.rootViewController else {
            return nil
        }
        var current = root
        while let next = current.presentedViewController { current = next }
        return current
    }
}

// MARK: - 便利扩展

extension WrapPinViewModel {
    var mapStyle: MapStyle {
        let style = UserDefaults.standard.string(forKey: "wrappin.mapStyle") ?? "standard"
        switch style {
        case "satellite": return .imagery
        case "hybrid": return .hybrid
        default: return .standard
        }
    }
}

// MARK: - 精确选点准星

/// 屏幕中心的准星（对齐 WrapPin 的 PrecisionMapPicker 中心标记）：
/// 一颗 64pt 玻璃圆 + scope 符号，拖动地图时它固定不动。
private struct PrecisionCrosshair: View {

    var body: some View {
        Image(systemName: "scope")
            .font(.system(size: 28, weight: .regular))
            .foregroundStyle(.white)
            .frame(width: 64, height: 64)
            .liquidGlassControl(in: Circle())
            .overlay(alignment: .center) {
                Circle()
                    .fill(.white)
                    .frame(width: 4, height: 4)
            }
            .accessibilityHidden(true)
    }
}
