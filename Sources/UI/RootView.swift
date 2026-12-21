//
//  RootView.swift
//  WrapPinLocation
//
//  主界面：地图 + 顶部常驻搜索 + 选中后才出现的底部区域内容框。
//  交互：搜索/点图选点 → 底部浮出「区域内容框」→ 定点模拟 或 加入路线 → 开始/停止。
//  未选中位置时不出现任何模拟按钮，界面保持干净。
//

import SwiftUI
import MapKit

public struct RootView: View {

    @ObservedObject var vm: WrapPinViewModel
    @State private var showSearchResults = false

    public init(vm: WrapPinViewModel) {
        self.vm = vm
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                mapLayer
                VStack(spacing: 8) {
                    searchBar
                    if showSearchResults, !vm.results.isEmpty {
                        resultsCard
                    }
                    Spacer(minLength: 0)
                    if showsBottomPanel {
                        bottomPanel
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .animation(.easeInOut(duration: 0.2), value: showsBottomPanel)
            }
            .navigationTitle("模拟定位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        vm.showPairingSheet = true
                    } label: {
                        Label(vm.pairingRecord == nil ? "配对" : "已配对", systemImage: vm.pairingRecord == nil ? "link.badge.plus" : "link.circle.fill")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("收藏地点与历史", systemImage: "star") { vm.showSavedPlaces = true }
                        Button("路线编辑", systemImage: "point.topleft.down.to.point.bottomright.curvepath") { vm.showRoutePanel = true }
                        Divider()
                        Button("连接检查", systemImage: "waveform.path.ecg") {
                            Task { await vm.runConnectionCheck() }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $vm.showPairingSheet) {
                PairingSheet(vm: vm)
            }
            .sheet(isPresented: $vm.showRoutePanel) {
                RoutePanel(vm: vm)
            }
            .sheet(isPresented: $vm.showSavedPlaces) {
                SavedPlacesSheet(vm: vm)
            }
        }
    }

    /// 只有选中了位置、或会话已经跑起来/刚失败时才露出底部面板。
    /// 没选点之前界面保持干净——不出现「模拟」按钮。
    private var showsBottomPanel: Bool {
        if vm.selectedPlace != nil { return true }
        if vm.session.state.isActive { return true }
        if case .failed = vm.session.state { return true }
        return false
    }

    // MARK: 地图

    private var mapLayer: some View {
        MapReader { proxy in
            Map(position: $vm.camera) {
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
                            .font(.title)
                            .foregroundStyle(.red)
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
            .mapControls {
                MapCompass()
                MapScaleView()
                MapUserLocationButton()
            }
            .mapStyle(vm.mapStyle)
            .onTapGesture { location in
                guard let coordinate = proxy.convert(location, from: .local) else { return }
                showSearchResults = false
                vm.pickOnMap(coordinate)
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    // MARK: 顶部搜索

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索地点 / 粘贴坐标", text: $vm.searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit {
                    showSearchResults = true
                    Task { await vm.runSearch() }
                }
            if vm.isSearching {
                ProgressView().scaleEffect(0.8)
            } else if !vm.searchText.isEmpty {
                Button {
                    vm.searchText = ""
                    vm.results = []
                    showSearchResults = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
            }
            Picker("范围", selection: $vm.scope) {
                ForEach(SearchScope.allCases) { scope in
                    Text(scope.title).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 88)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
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
                    Divider()
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(maxHeight: 220)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: 底部区域内容框（选中位置后才出现）

    private var bottomPanel: some View {
        VStack(spacing: 10) {
            if let place = vm.selectedPlace {
                selectionCard(place)
            }
            if vm.session.state.isActive || vm.session.lastError != nil {
                statusCard
            }
            actionRow
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func selectionCard(_ place: Place) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "mappin.circle.fill")
                .font(.title3)
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if !place.detail.isEmpty {
                    Text(place.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(place.coordinate.formatted(5))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button {
                vm.selectedPlace = nil
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private var statusCard: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(vm.session.state.label).font(.footnote.weight(.medium))
                if let current = vm.session.current {
                    Text(current.formatted(5)).font(.caption2).foregroundStyle(.secondary)
                }
                if vm.session.hasRoute {
                    Text("剩余 \(Int(vm.session.remainingMeters)) m · 预计 \(etaText)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let error = vm.session.lastError {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(3)
                }
            }
            Spacer()
        }
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            Button {
                Task { await vm.startFixedAtSelection() }
            } label: {
                Label("定点模拟", systemImage: "mappin.and.ellipse")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(vm.selectedPlace == nil || vm.session.state.isBusy)

            if vm.session.state.isActive {
                Button(role: .destructive) {
                    Task { await vm.stopAndRestore() }
                } label: {
                    Label("停止并恢复", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            } else {
                Button {
                    vm.showRoutePanel = true
                } label: {
                    Label("路线", systemImage: "figure.walk.motion")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var statusColor: Color {
        switch vm.session.state {
        case .fixed, .route: return .green
        case .paused: return .orange
        case .preparing, .restoring: return .blue
        case .failed: return .red
        case .idle: return .gray
        }
    }

    private var etaText: String {
        guard let eta = vm.session.eta else { return "—" }
        let minutes = Int(eta / 60)
        return minutes >= 1 ? "\(minutes) 分钟" : "\(Int(eta)) 秒"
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
