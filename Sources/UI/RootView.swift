//
//  RootView.swift
//  WrapPinLocation
//
//  主界面：对齐 WrapPin 1.0.29 的布局。
//    第 1 行  搜索胶囊 + 「国内 / 海外」胶囊
//    第 2 行  「● 已就绪 ›」状态胶囊 + 配对 / 收藏 / 设置 三个圆按钮
//    地图     系统蓝点（真实位置）+ 选中点红针 + 模拟位置圆点
//    右侧     回到当前位置 / 回到选中点 两个圆按钮
//    底部     未选中 → 提示卡；选中 → 区域内容框（含开始模拟、预览步行/驾车）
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
            .sheet(isPresented: $vm.showRoutePanel) { RoutePanel(vm: vm) }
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
                showSearchResults = false
                vm.pickOnMap(coordinate)
            }
            .ignoresSafeArea()
        }
    }

    // MARK: 浮层

    private var controlsOverlay: some View {
        VStack(spacing: 8) {
            topSearchRow

            if showSearchResults, !vm.results.isEmpty {
                resultsCard
            }

            topActionRow

            Spacer(minLength: 0)

            HStack {
                Spacer()
                VStack(spacing: 10) {
                    circleButton("location.viewfinder", filled: false) {
                        vm.recenterOnUserLocation()
                    }
                    circleButton("location.north.fill", filled: true) {
                        vm.recenterOnSelection()
                    }
                }
            }
            .padding(.trailing, 2)

            if let place = vm.selectedPlace {
                selectionSheet(place)
            } else {
                hintCard
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .animation(.easeInOut(duration: 0.22), value: vm.selectedPlace?.id)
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
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))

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
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: 第 2 行：状态 + 圆按钮

    private var topActionRow: some View {
        HStack(spacing: 8) {
            Button {
                vm.showStatusSheet = true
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
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)

            circleButton("link", filled: vm.pairingRecord != nil) { vm.showPairingSheet = true }
            circleButton("tray.full", filled: false) { vm.showSavedPlaces = true }
            circleButton("gearshape", filled: false) { vm.showSettings = true }
        }
    }

    private func circleButton(_ icon: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(filled ? Color.white : Color.primary)
                .frame(width: 40, height: 40)
                .background {
                    if filled {
                        Circle().fill(Color.accentColor)
                    } else {
                        Circle().fill(.regularMaterial)
                            .overlay(Circle().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
                    }
                }
        }
        .buttonStyle(.plain)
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
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                    Text("GCJ-02 校正").tag(CoordinateMode.gcj02)
                    Text("WGS84 原样").tag(CoordinateMode.wgs84)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("中国大陆可先试 GCJ-02；位置有偏差就切换 WGS84。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Task {
                    if vm.session.state.isActive {
                        await vm.stopAndRestore()
                    } else {
                        await vm.startFixedAtSelection()
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if vm.session.state.isBusy {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: vm.session.state.isActive ? "stop.fill" : "location.north.fill")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    Text(primaryActionTitle).font(.system(size: 16, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .foregroundStyle(.white)
                .background(
                    vm.session.state.isActive ? Color.red : Color.accentColor,
                    in: RoundedRectangle(cornerRadius: 25, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(vm.session.state.isBusy)

            HStack(spacing: 10) {
                previewButton("预览步行", icon: "figure.walk", kind: .walking)
                previewButton("预览驾车", icon: "car.fill", kind: .driving)
            }

            if let error = vm.session.lastError {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            } else {
                Text("准备好后即可开始。停止后会恢复这台 iPhone 的真实位置。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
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

    // MARK: 连接状态

    private var statusSheet: some View {
        NavigationStack {
            ScrollView {
                Text(vm.diagnostics.isEmpty ? "正在检查…" : vm.diagnostics)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("连接状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { vm.showStatusSheet = false }
                }
            }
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
        if vm.session.state.isActive { return "停止并恢复" }
        return "开始模拟定位"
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
