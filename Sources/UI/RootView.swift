//
//  RootView.swift
//  WrapPinLocation
//
//  主界面：对齐 WrapPin 1.0.29 的布局 + 液体玻璃质感。
//    第 1 行  搜索胶囊 + 「国内 / 海外」胶囊
//    第 2 行  「● 已就绪 ›」状态胶囊（配对入口在这里面）+ 路线 / 收藏 / 设置 三个圆按钮
//    地图     系统蓝点（真实位置）+ 选中点红针 + 模拟位置圆点
//    右侧     回到当前位置（单个白底蓝箭头）
//    底部     提示卡 / 区域内容框（日志只在「已就绪」面板里，首页不常驻）
//    路线     点曲线图标后切换成「自定义路线」模式：顶部返回 + 标题，底部路线卡片
//
//  进入页面会默认定位一次，把地图落到自己当前位置。
//

import SwiftUI
import MapKit
import UIKit

public struct RootView: View {

    @ObservedObject var vm: WrapPinViewModel

    @State private var showSearchResults = false
    @State private var didCopyCoordinate = false
    /// 路线模式：点「地图选点」后为 true，提示可以在地图上取点。
    @State private var routePicking = false
    /// 回环提示面板里的检测状态
    @State private var checkingLoopback = false
    @State private var loopbackMessage = "正在检测这台 iPhone…"

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                mapLayer
                controlsOverlay
            }
            .toolbar(.hidden, for: .navigationBar)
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
            .sheet(isPresented: $vm.showLoopbackSheet) { loopbackSheet }
        }
    }

    // MARK: 地图

    private var mapLayer: some View {
        MapReader { proxy in
            Map(position: $vm.camera) {
                UserAnnotation()

                if let path = vm.previewPath {
                    MapPolyline(coordinates: path.simplified().map { $0.clCoordinate })
                        .stroke(Color.accentColor.opacity(0.85), lineWidth: 5)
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
                    Annotation(selected.displayTitle, coordinate: selected.coordinate.clCoordinate) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(.red)
                            .background(Circle().fill(.white).padding(3))
                    }
                }

                if let current = vm.session.current {
                    Annotation("模拟位置", coordinate: current.clCoordinate) {
                        ZStack {
                            Circle().fill(Color.accentColor.opacity(0.18)).frame(width: 46, height: 46)
                            Circle().fill(Color.accentColor).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(.white, lineWidth: 2))
                        }
                    }
                }
            }
            .mapStyle(vm.mapStyle)
            .onTapGesture { location in
                guard let coordinate = proxy.convert(location, from: .local) else { return }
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
            }
            .ignoresSafeArea()
        }
    }

    // MARK: 浮层

    private var controlsOverlay: some View {
        VStack(spacing: 10) {
            if vm.showRoutePanel {
                routeTopBar
            } else {
                topSearchRow

                if showSearchResults, !vm.results.isEmpty {
                    resultsCard
                }

                topActionRow
            }

            Spacer(minLength: 0)

            HStack {
                Spacer()
                // 右下角单个白底蓝箭头：点击把地图移到当前位置
                GlassCircleButton(icon: "location.north.fill", tint: .blue, iconSize: 17) {
                    vm.recenterOnUserLocation()
                }
            }
            .padding(.trailing, 2)

            if vm.showRoutePanel {
                if routePicking {
                    routePickingHint
                }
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
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                if let place = vm.selectedPlace {
                    selectionSheet(place)
                } else {
                    hintCard
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: vm.selectedPlace?.id)
        .animation(.spring(response: 0.34, dampingFraction: 0.85), value: vm.showRoutePanel)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: routePicking)
    }

    // MARK: 路线模式顶栏

    private var routeTopBar: some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    vm.showRoutePanel = false
                    routePicking = false
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .glassCapsule()
            }
            .buttonStyle(PressableButtonStyle())

            Spacer(minLength: 0)

            Text("自定义路线")
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 16)
                .frame(height: 38)
                .glassCapsule()

            Spacer(minLength: 0)

            // 占位，保证标题真正居中
            Color.clear.frame(width: 40, height: 40)
        }
    }

    private var routePickingHint: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 13))
                .foregroundStyle(Color.accentColor)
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
            .buttonStyle(PressableButtonStyle(scale: 0.94, haptic: nil))
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .glassCapsule()
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: 第 1 行：搜索

    private var topSearchRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索地点或输入坐标", text: $vm.searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 15))
                    .onSubmit {
                        showSearchResults = true
                        Task { await vm.runSearch() }
                    }
                if vm.isSearching {
                    ProgressView().scaleEffect(0.7)
                } else if !vm.searchText.isEmpty {
                    Button {
                        vm.searchText = ""
                        vm.results = []
                        showSearchResults = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .glassCapsule()

            scopeButton
        }
    }

    private var scopeButton: some View {
        Menu {
            ForEach(SearchScope.allCases) { scope in
                Button {
                    vm.scope = scope
                    vm.persistPreferences()
                } label: {
                    if vm.scope == scope {
                        Label(scope.title, systemImage: "checkmark")
                    } else {
                        Text(scope.title)
                    }
                }
            }
        } label: {
            Text(vm.scope.title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 15)
                .frame(height: 44)
                .glassCapsule()
        }
    }

    private var resultsCard: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.results) { place in
                    Button {
                        vm.selectedPlace = place
                        vm.camera = .region(MKCoordinateRegion(center: place.coordinate.clCoordinate,
                                                               latitudinalMeters: 2000, longitudinalMeters: 2000))
                        showSearchResults = false
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.displayTitle).font(.subheadline.weight(.medium))
                            if !place.detail.isEmpty {
                                Text(place.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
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
        .glassRounded(14)
    }

    // MARK: 第 2 行：状态 + 圆按钮

    private var topActionRow: some View {
        HStack(spacing: 8) {
            // 「已就绪」点开后是连接状态面板，配对文件入口收在里面
            Button {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    vm.showStatusSheet = true
                }
                Task { await vm.runConnectionCheck() }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusText).font(.system(size: 13.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13)
                .frame(height: 38)
                .glassCapsule()
            }
            .buttonStyle(PressableButtonStyle())

            Spacer(minLength: 0)

            // 自定义路线（曲线图标）
            GlassCircleButton(icon: "point.topleft.down.to.point.bottomright.curvepath", iconSize: 15) {
                vm.showRoutePanel = true
            }
            GlassCircleButton(icon: "tray.full") { vm.showSavedPlaces = true }
            GlassCircleButton(icon: "gearshape") { vm.showSettings = true }
        }
    }

    // MARK: 底部：提示 / 区域内容框

    private var hintCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.tap.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("选择位置").font(.system(size: 15, weight: .medium))
                Text("搜索地点，或轻点地图选取位置。")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .glassRounded(16)
    }

    private func selectionSheet(_ place: Place) -> some View {
        VStack(spacing: 12) {
            Capsule()
                .fill(Color.secondary.opacity(0.28))
                .frame(width: 36, height: 5)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(place.displayTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                    if !place.detail.isEmpty {
                        Text(place.detail)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button {
                        UIPasteboard.general.string = place.coordinate.formatted(6)
                        didCopyCoordinate = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            didCopyCoordinate = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: didCopyCoordinate ? "checkmark" : "doc.on.doc")
                            Text(didCopyCoordinate ? "已复制" : "复制坐标")
                        }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 3)
                }
                Spacer(minLength: 0)
                VStack(spacing: 12) {
                    Button { vm.addFavourite(place) } label: {
                        Image(systemName: "heart")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    Button { vm.clearSelection() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("模拟坐标方式")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                Picker("模拟坐标方式", selection: Binding(
                    get: { vm.coordinateMode },
                    set: { vm.applyCoordinateMode($0) }
                )) {
                    Text("GCJ-02 校正（默认）").tag(CoordinateMode.gcj02)
                    Text("WGS84 原样").tag(CoordinateMode.wgs84)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("国内地图默认 GCJ-02，写入设备前自动换算 WGS84；GPX / 海外坐标选 WGS84 原样。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Task {
                    if vm.session.state.isActive {
                        vm.moveActiveSessionToSelection()
                    } else {
                        await vm.startFixedAtSelection()
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if vm.session.state.isBusy {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: vm.session.state.isActive
                              ? "arrow.triangle.2.circlepath" : "location.north.fill")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    Text(primaryActionTitle).font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .foregroundStyle(.white)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                .opacity(vm.session.state.isActive && !vm.isSimulatingSelection ? 0.5 : 1)
            }
            .buttonStyle(.plain)
            .disabled(vm.session.state.isBusy
                      || (vm.session.state.isActive && !vm.isSimulatingSelection))

            HStack(spacing: 10) {
                previewButton("预览步行", icon: "figure.walk", kind: .walking)
                previewButton("预览驾车", icon: "car.fill", kind: .driving)
            }

            if vm.session.state.isActive {
                Button {
                    Task { await vm.stopAndRestore() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "stop.fill").font(.system(size: 13))
                        Text("停止模拟并恢复").font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Color.red.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(vm.session.state.isBusy)
            }

            if let error = vm.session.lastError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            } else if vm.session.state.isActive {
                Text(statusFooterText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("准备好后即可开始。停止后会恢复这台 iPhone 的真实位置。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(14)
        .glassRounded(24)
    }

    private func previewButton(_ title: String, icon: String, kind: RouteKind) -> some View {
        Button {
            vm.previewRoute(kind)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 14))
                Text(title).font(.system(size: 14, weight: .medium))
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: 本地回环通道提示

    /// 没开 LocalDevVPN / 宿主回环扩展时的提示面板（对齐 WrapPin 的引导样式）。
    private var loopbackSheet: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.secondary.opacity(0.28))
                .frame(width: 36, height: 5)
                .padding(.top, 8)

            Spacer(minLength: 18)

            ZStack {
                Circle()
                    .fill(
                        LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 1.0),
                                                Color(red: 0.20, green: 0.40, blue: 0.95)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .frame(width: 76, height: 76)
                Image(systemName: "wifi")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text("需要本地回环通道")
                .font(.system(size: 22, weight: .semibold))
                .padding(.top, 18)

            Text("插件通过 10.7.0.1 访问本机 iPhone 的 62078 / 49152 端口。\n请打开 LocalDevVPN（或宿主内置回环扩展）并连接，\n然后返回重试。")
                .font(.system(size: 13.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 10)

            HStack(spacing: 8) {
                if checkingLoopback {
                    ProgressView().scaleEffect(0.8)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 12))
                }
                Text(loopbackMessage)
                    .font(.system(size: 13, weight: .medium))
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .background(Color.primary.opacity(0.07), in: Capsule())
            .padding(.top, 20)

            Spacer(minLength: 18)

            VStack(spacing: 10) {
                Button {
                    Task {
                        checkingLoopback = true
                        loopbackMessage = "正在检测这台 iPhone…"
                        let ok = await vm.retryLoopbackChannel()
                        checkingLoopback = false
                        loopbackMessage = ok ? "通道已就绪，可以继续了" : "仍未连上，请确认 LocalDevVPN 已连接"
                    }
                } label: {
                    Text(checkingLoopback ? "正在检测…" : "重试检测")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(checkingLoopback)

                Button {
                    openLocalDevVPN()
                } label: {
                    Text("打开 LocalDevVPN")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    vm.showLoopbackSheet = false
                } label: {
                    Text("取消")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
    }

    private func openLocalDevVPN() {
        for scheme in ["localdevvpn://", "LocalDevVPN://"] {
            guard let url = URL(string: scheme) else { continue }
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
                            Text("宿主进程在下面这一步中断了：\n\(crash)")
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("配对文件") {
                    if let record = vm.pairingRecord {
                        LabeledContent("设备标识", value: record.summary)
                    } else {
                        LabeledContent("状态", value: "未导入")
                    }
                    Button {
                        vm.showStatusSheet = false
                        // 等当前 sheet 收完再弹配对页，否则会互相顶掉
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
                }
                // v1.0.24：导出图标与「完成」必须是同一组，否则 iOS 26 会把
                // ToolbarItem 里的 HStack 拆成两颗各自带玻璃底的独立按钮，
                // 看起来就是「右上角两个按钮分开」。ToolbarItemGroup 才会渲染成一个整体。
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

    // MARK: 计算属性

    private var statusText: String {
        switch vm.session.state {
        case .idle: return "已就绪"
        default: return vm.session.state.label
        }
    }

    private var primaryActionTitle: String {
        if vm.session.state.isBusy { return "正在准备…" }
        if vm.session.state.isActive {
            return vm.isSimulatingSelection ? "更换模拟位置" : "正在使用此位置"
        }
        return "开始模拟定位"
    }

    /// 已模拟时底部的「当前使用 X。更新后将移动到 Y。」
    private var statusFooterText: String {
        let current = vm.activePlaceName ?? "当前位置"
        if vm.isSimulatingSelection, let place = vm.selectedPlace {
            return "当前使用 \(current)。更新后将移动到 \(place.displayTitle)。"
        }
        return "当前使用 \(current)。停止后会恢复这台 iPhone 的真实位置。"
    }

    private var statusColor: Color {
        switch vm.session.state {
        case .fixed, .route: return .green
        case .paused: return .orange
        case .preparing, .restoring: return .blue
        case .failed: return .red
        case .idle: return .green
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
            "会话状态：\(vm.session.state.label)",
        ]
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
