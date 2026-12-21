//
//  RootView.swift
//  WrapPinLocation
//
//  主界面：一张地图 + 顶部搜索 + 底部会话控制。
//  交互骨架对齐 WrapPin：搜索/点图选点 → 定点模拟 或 加入路线 → 开始/停止。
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
            ZStack(alignment: .bottom) {
                mapLayer
                bottomStack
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
                vm.pickOnMap(coordinate)
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    // MARK: 底部面板

    private var bottomStack: some View {
        VStack(spacing: 10) {
            searchField
            if !vm.results.isEmpty, showSearchResults {
                searchResultsList
            }
            statusCard
            actionRow
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索地点，或粘贴坐标 35.6586, 139.7454", text: $vm.searchText)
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
            .frame(width: 96)
        }
    }

    private var searchResultsList: some View {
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
        }
        .frame(maxHeight: 200)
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
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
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
