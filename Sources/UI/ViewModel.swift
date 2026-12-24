//
//  ViewModel.swift
//  WrapPinLocation
//
//  视图层状态聚合：把会话、搜索、收藏、路线编排成一个 ObservableObject，
//  视图只读属性 + 调方法，不直接碰 FFI / 网络。
//

import Foundation
import SwiftUI
import MapKit
import Combine
import Network
import UIKit
import GnoixPluginKit

@MainActor
public final class WrapPinViewModel: ObservableObject {

    // MARK: 依赖

    public let session: LocationSession
    public let favourites: FavouritesStore
    public let geocoding: GeocodingService
    public let pairing: PairingStore
    public let tunnel: TunnelController
    /// 这台 iPhone 的真实位置（只用于把地图移到当前位置 + 蓝点）
    public let userLocation = UserLocationProvider()
    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging

    // MARK: 选择与搜索

    @Published public var searchText: String = ""
    @Published public var results: [Place] = []
    @Published public var isSearching = false
    @Published public var searchError: String?
    @Published public var selectedPlace: Place?
    @Published public var scope: SearchScope = .domestic
    /// 默认 GCJ-02：MapKit 与国内搜索在国内返回的都是 GCJ-02，
    /// 送设备前由 SimCoordinate.deviceCoordinate 换算成 WGS84；
    /// 旧版默认 .wgs84 会把火星坐标直接写入设备，产生约 500~600m 偏差。
    @Published public var coordinateMode: CoordinateMode = .gcj02

    // MARK: 路线

    @Published public var routePoints: [RoutePoint] = []
    @Published public var routeKind: RouteKind = .straightLine
    @Published public var speedPreset: SpeedSetting.Preset = .normal
    @Published public var customSpeed: Double = 20
    @Published public var previewPaths: [RoutePath] = []
    @Published public var selectedRouteIndex = 0
    /// 当前选中的候选路线：地图高亮、面板指标、「开始模拟」都用它。
    public var previewPath: RoutePath? {
        previewPaths.indices.contains(selectedRouteIndex) ? previewPaths[selectedRouteIndex] : nil
    }
    @Published public var isBuildingRoute = false
    @Published public var routeError: String?

    // MARK: 面板

    @Published public var camera: MapCameraPosition = .automatic
    @Published public var showPairingSheet = false
    @Published public var showRoutePanel = false
    @Published public var showSavedPlaces = false
    @Published public var showSettings = false
    @Published public var showStatusSheet = false
    @Published public var pairingRecord: PairingRecord?
    @Published public var diagnostics: String = ""
    /// 当前正在模拟的地点名（用于「当前使用 X。更新后将移动到 Y。」文案）
    @Published public var activePlaceName: String?
    /// 上一次运行是否死在连接过程中（崩溃后重开 App 时能提示死在哪一步）。
    @Published public var previousCrash: String? = TraceLog.crashedMidway
    @Published public var keepAliveEnabled: Bool
    /// 宿主当前是否在蜂窝网络（「连接状态」里显示网络环境）
    @Published public private(set) var isOnCellular = false

    /// v1.0.49：回环 VPN（宿主「回环 VPN · LocalDevVPN」）没开时的提示面板。
    /// v1.0.35 有过这块，v1.0.41 连体检整段删掉时一起没了 —— 结果用户看到「地址都不通」
    /// 的红字，却不知道该去宿主里把那个开关打开。
    @Published public var showLoopbackPrompt = false
    /// 面板里那行实时检测结果
    @Published public var loopbackProbeText = ""
    /// 「重试检测」是否正在跑
    @Published public var isCheckingLoopback = false

    /// v1.0.50：设置里的「隧道跳转」选中的 App（连不上时自动拉起它）。
    @Published public var tunnelJumpApp: TunnelJumpApp = .localDevVPN
    /// 拉不起所选 App 时的红字（对应上游那张「无法打开所选隧道应用…安装 X」）。
    @Published public var tunnelJumpError: String?
    /// v1.0.51：蜂窝下从隧道 App 回来、会话真的连上了 → 上游图2「现在可以重新开启蜂窝网络」。
    @Published public var showTunnelSuccess = false
    /// 已经跳去隧道 App，等用户回到前台后再探一次。
    private var pendingReturnFromTunnel = false

    /// v1.0.37：连接过程的实时进度（轨迹的最后一步），显示在「建立中」下面。
    /// 以前那段转圈是静止的，用户根本分不清是在干活还是已经卡死。
    @Published public var progressText: String = ""
    /// 体检是否在跑。连点「刷新」会起两路并发 FFI 调用 —— 真机日志里
    /// 轨迹行两两成对就是这么来的，所以这里挡一道。
    @Published public var isCheckingConnection = false

    private let pathMonitor = NWPathMonitor()

    private var cancellables: Set<AnyCancellable> = []
    /// 进页面只自动定位一次，之后交给用户手动点「回到当前位置」
    private var hasAutoLocated = false

    public init(context: GnoixModuleContext) {
        self.preferences = context.preferences
        self.logger = context.logger

        let pairingStore = PairingStore(preferences: context.preferences, logger: context.logger)
        let tunnelController = TunnelController(preferences: context.preferences, logger: context.logger)
        self.pairing = pairingStore
        self.tunnel = tunnelController
        self.favourites = FavouritesStore(storage: context.storage, logger: context.logger)
        self.geocoding = GeocodingService(preferences: context.preferences, logger: context.logger)
        self.session = LocationSession(preferences: context.preferences,
                                       logger: context.logger,
                                       tunnel: tunnelController,
                                       pairingStore: pairingStore)
        self.keepAliveEnabled = context.preferences.bool(forKey: "wrappin.keepAlive")
        // v1.0.22 换 key 迁移：老用户 preferences 里存的是 "wgs84"，
        // 继续沿用会导致国内地图选点偏移 ~600m；新 key 默认 gcj02。
        self.coordinateMode = CoordinateMode(rawValue: context.preferences.string(forKey: "wrappin.coordinateMode.v2") ?? "gcj02") ?? .gcj02
        self.scope = SearchScope(rawValue: context.preferences.string(forKey: "wrappin.searchScope") ?? "domestic") ?? .domestic
        // v1.0.50：隧道跳转选中的 App（没存过默认 LocalDevVPN）
        self.tunnelJumpApp = TunnelJumpApp.stored(context.preferences.string(forKey: TunnelJumpApp.preferencesKey) ?? "")
        self.pairingRecord = pairingStore.load()

        // 把会话状态转发给视图（LocationSession 自身也是 ObservableObject，这里做一次桥接）
        session.objectWillChange
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
            }
            .store(in: &cancellables)

        // 只在状态真的变化时才改 @Published，避免拖动地图时被网络回调打断
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.status == .satisfied && path.usesInterfaceType(.cellular)
            Task { @MainActor in
                guard let self, self.isOnCellular != cellular else { return }
                self.isOnCellular = cellular
            }
        }
        // v1.0.37：把轨迹的最后一步接到 progressText。
        // 「建立中」下面会实时滚「RSD：10.7.0.1:52748 没有监听，跳过」这类行，
        // 用户一眼就能看出是在干活、卡在哪、还是已经放弃了。
        TraceLog.onStep = { [weak self] text in
            Task { @MainActor in
                self?.progressText = text
            }
        }

        pathMonitor.start(queue: DispatchQueue(label: "wrappin.network.path"))
    }

    // MARK: 生命周期

    public func onAppear() {
        pairingRecord = pairing.load()

        // v1.0.24：这里是「宿主点定位 tab 卡死」的根因位置。
        // 旧代码在 onAppear 里同步做 FFI 加载 + tunnel.probe()；而回环通道没开时
        // 10.7.0.1 不可达，阻塞式 connect 要等内核 SYN 重传完（约 75 秒）才返回，
        // 主线程被占满，宿主就表现为整个界面冻住。现在两件事都挪出主线程。
        Task.detached(priority: .userInitiated) {
            let ok = IDeviceFFI.shared.prepare()
            TraceLog.step("FFI 预加载：\(ok ? "可用" : "不可用")")
        }
        Task { [weak self] in
            guard let self else { return }
            let probe = await self.tunnel.probe()
            self.logger.log("[WrapPin] 通道探测：\(probe.label)", level: .info, tag: "tunnel")
        }

        // 进页面默认定位一次，把地图落到自己当前位置
        focusOnUserLocation()
    }

    // MARK: 当前位置

    /// 取一次真实位置并移动镜头。`force` 为 false 时只在首次进入页面时自动触发。
    public func focusOnUserLocation(force: Bool = false) {
        if !force {
            guard !hasAutoLocated else { return }
            hasAutoLocated = true
        }
        userLocation.requestOnce { [weak self] coordinate in
            Task { @MainActor in
                guard let self else { return }
                // 用户已经手动选过点就不抢镜头，只保留蓝点
                if self.selectedPlace == nil {
                    self.camera = .region(MKCoordinateRegion(center: coordinate,
                                                             latitudinalMeters: 3000,
                                                             longitudinalMeters: 3000))
                }
                self.logger.log("[WrapPin] 当前位置 \(String(format: "%.5f", coordinate.latitude)), \(String(format: "%.5f", coordinate.longitude))",
                                level: .info, tag: "location")
            }
        }
    }

    /// 地图右下角那颗靶心：回到当前位置；没定位到就回到选中点。
    public func recenterOnUserLocation() {
        if let here = userLocation.coordinate {
            camera = .region(MKCoordinateRegion(center: here,
                                                latitudinalMeters: 3000,
                                                longitudinalMeters: 3000))
            return
        }
        recenterOnSelection()
        focusOnUserLocation(force: true)
    }

    /// 回到当前选中的点（会话激活时回到模拟位置）。
    public func recenterOnSelection() {
        if let current = session.current {
            camera = .region(MKCoordinateRegion(center: current.clCoordinate,
                                                latitudinalMeters: 1200,
                                                longitudinalMeters: 1200))
        } else if let place = selectedPlace {
            camera = .region(MKCoordinateRegion(center: place.coordinate.clCoordinate,
                                                latitudinalMeters: 1200,
                                                longitudinalMeters: 1200))
        }
    }

    public func onDisappear() {
        // 离开 Tab 不停止模拟：WrapPin 的语义是「切到别的 App 继续跑」。
        // 只有用户主动停止或宿主卸载模块时才恢复真实位置。
    }

    public func unload() {
        session.reset()
    }

    // MARK: 搜索

    public func runSearch() async {
        let query = searchText
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isSearching = true
        searchError = nil
        defer { isSearching = false }
        do {
            let places = try await geocoding.search(query: query, scope: scope, mode: coordinateMode)
            results = places
            favourites.recordSearch(query)
            if let first = places.first {
                selectedPlace = first
                camera = .region(MKCoordinateRegion(center: first.coordinate.clCoordinate,
                                                    latitudinalMeters: 2500, longitudinalMeters: 2500))
            }
        } catch {
            searchError = error.localizedDescription
            results = []
        }
    }

    public func pickOnMap(_ coordinate: CLLocationCoordinate2D) {
        let sim = SimCoordinate(latitude: coordinate.latitude,
                                longitude: coordinate.longitude,
                                mode: recommendedMode(for: coordinate))
        let place = Place(name: "地图选点", detail: sim.formatted(5), coordinate: sim)
        selectedPlace = place
        Task {
            let enriched = await geocoding.reverse(sim)
            selectedPlace = Place(name: enriched.name, detail: enriched.detail, coordinate: sim)
        }
    }

    /// 坐标基准跟着「来源」走，对齐 WrapPin 的 `FixedCoordinateMode.recommended(for:)`：
    /// 国内 MapKit / 搜索结果是 GCJ-02，海外是 WGS84。
    ///
    /// 以前这里用的是全局记住的 `coordinateMode` —— 用户只要试过一次「WGS84 原样」，
    /// 之后每次国内地图选点都会被当成 WGS84 原样写进设备，整整偏 ~500 米。
    private func recommendedMode(for coordinate: CLLocationCoordinate2D) -> CoordinateMode {
        CoordinateConverter.outOfChina(latitude: coordinate.latitude,
                                       longitude: coordinate.longitude) ? .wgs84 : .gcj02
    }

    /// 切换「模拟坐标方式」：**只换显示基准，物理点不变**。
    ///
    /// v1.0.33：以前这里只改 `mode` 标记、数值不动 —— 于是「国内地图选点（GCJ-02）」
    /// 切到「WGS84 原样」后，那串 GCJ 数字被当成 WGS84 原样写进设备，
    /// 模拟位置整整偏 ~500 米（和 GCJ-02 校正 对不上）。
    /// 现在切基准时把数值一起换算：GCJ-02 校正 ↔ WGS84 原样 指向同一个点，
    /// 设备端看到的模拟位置永远和你点的那个点重合。
    public func applyCoordinateMode(_ mode: CoordinateMode) {
        coordinateMode = mode
        preferences.set(mode.rawValue, forKey: "wrappin.coordinateMode.v2")
        guard var place = selectedPlace, place.coordinate.mode != mode else { return }

        var latitude = place.coordinate.latitude
        var longitude = place.coordinate.longitude
        switch (place.coordinate.mode, mode) {
        case (.gcj02, .wgs84):
            let wgs = CoordinateConverter.gcj02ToWGS84(latitude: latitude, longitude: longitude)
            latitude = wgs.latitude
            longitude = wgs.longitude
        case (.wgs84, .gcj02):
            let gcj = CoordinateConverter.wgs84ToGCJ02(latitude: latitude, longitude: longitude)
            latitude = gcj.latitude
            longitude = gcj.longitude
        default:
            break
        }
        place.coordinate = SimCoordinate(latitude: latitude, longitude: longitude, mode: mode)
        selectedPlace = place

        // 已经在模拟：立刻把换算后的坐标推给设备，别等用户再点一次
        if session.state.isActive {
            moveActiveSessionToSelection()
        }
    }

    public func clearSelection() {
        selectedPlace = nil
    }

    /// 「预览步行 / 预览驾车」：以当前位置为起点、选中点为终点组一条两点路线。
    public func previewRoute(_ kind: RouteKind) {
        guard let place = selectedPlace else { return }
        routeKind = kind
        var points: [RoutePoint] = []
        if let here = userLocation.coordinate {
            let sim = SimCoordinate(latitude: here.latitude, longitude: here.longitude, mode: .wgs84)
            points.append(RoutePoint(place: Place(name: "当前位置",
                                                 detail: sim.formatted(5),
                                                 coordinate: sim)))
        }
        points.append(RoutePoint(place: place))
        routePoints = points
        clearRoutePreview()
        showRoutePanel = true
    }

    public var speedSetting: SpeedSetting {
        if speedPreset == .custom {
            return SpeedSetting(preset: .custom, kmh: customSpeed)
        }
        return SpeedSetting(preset: speedPreset)
    }

    // MARK: 收藏

    /// 收藏数据的变更计数。
    ///
    /// v1.0.45：`FavouritesStore` 是纯文件读写，没有 Combine 发布 ——
    /// 收藏按钮点下去只改了磁盘上的 JSON，没有任何东西通知 SwiftUI，
    /// 于是卡片上的爱心不变色、再点也不会取消（真机反馈）。
    /// 这里用一个计数器把「收藏变了」这件事推给视图，卡片和设置页的计数都能立刻刷新。
    @Published public private(set) var favouritesRevision = 0

    /// 这个点是不是已经收藏过（5 米内算同一个点）。
    public func isFavourite(_ place: Place?) -> Bool {
        guard let place else { return false }
        return favourites.favourites().contains { item in
            GeoMath.distance(from: item.coordinate.deviceCoordinate,
                             to: place.coordinate.deviceCoordinate) < 5
        }
    }

    public func addFavourite(_ place: Place) {
        favourites.addFavourite(name: place.name, coordinate: place.coordinate)
        favouritesRevision &+= 1
        logger.log("[WrapPin] 已收藏 \(place.displayTitle)", level: .info, tag: "favourite")
    }

    /// 取消收藏。视图层不要再直接调 `favourites.removeFavourite`，
    /// 否则计数器不动，界面又变成不刷新的老样子。
    public func removeFavourite(id: UUID) {
        favourites.removeFavourite(id: id)
        favouritesRevision &+= 1
        logger.log("[WrapPin] 已取消收藏", level: .info, tag: "favourite")
    }

    /// 设置页「清空全部本地数据」：清完顺手推一次刷新，否则页面上的计数还是旧的。
    public func clearSavedData() {
        favourites.clearFavourites()
        favourites.clearHistory()
        favourites.clearRoutes()
        favourites.clearRecents()
        favouritesRevision &+= 1
        logger.log("[WrapPin] 已清空收藏 / 历史 / 路线 / 最近搜索", level: .info, tag: "favourite")
    }

    /// 收藏 / 取消收藏当前选中的点，返回操作后是否处于「已收藏」。
    @discardableResult
    public func toggleFavourite() -> Bool {
        guard let place = selectedPlace else { return false }
        if let existing = favourites.favourites().first(where: { item in
            GeoMath.distance(from: item.coordinate.deviceCoordinate,
                             to: place.coordinate.deviceCoordinate) < 5
        }) {
            removeFavourite(id: existing.id)
            return false
        }
        addFavourite(place)
        return true
    }

    public func startFavourite(_ favourite: Favourite) {
        let place = Place(name: favourite.name, detail: favourite.coordinate.formatted(5), coordinate: favourite.coordinate)
        Task {
            await session.startFixed(place)
            if session.state.isActive {
                activePlaceName = place.displayTitle
                favourites.recordHistory(name: place.name, coordinate: place.coordinate)
            }
        }
    }

    // MARK: 定点

    public func startFixedAtSelection() async {
        guard let place = selectedPlace else { return }
        await session.startFixed(place)
        if session.state.isActive {
            activePlaceName = place.displayTitle
            favourites.recordHistory(name: place.displayTitle, coordinate: place.coordinate)
            rememberLastTarget(place)
        }
    }

    public func moveActiveSessionToSelection() {
        guard let place = selectedPlace else { return }
        session.moveTo(place)
        if session.state.isActive {
            activePlaceName = place.displayTitle
            rememberLastTarget(place)
        }
    }

    // MARK: 上次模拟目标（崩溃后重开 App 的恢复入口）

    private static let lastTargetKey = "wrappin.lastTarget"

    /// 记下当前正在模拟的点：App 被杀掉时，重开可以问「要不要接着模拟这里」。
    public func rememberLastTarget(_ place: Place) {
        let raw = String(
            format: "%.7f,%.7f,%@",
            locale: Locale(identifier: "en_US_POSIX"),
            place.coordinate.latitude,
            place.coordinate.longitude,
            place.coordinate.mode.rawValue
        )
        preferences.set(raw, forKey: Self.lastTargetKey)
        preferences.set(place.displayTitle, forKey: Self.lastTargetKey + ".name")
    }

    public func clearLastTarget() {
        preferences.removeObject(forKey: Self.lastTargetKey)
        preferences.removeObject(forKey: Self.lastTargetKey + ".name")
    }

    public var lastTarget: Place? {
        guard let raw = preferences.string(forKey: Self.lastTargetKey) else { return nil }
        let parts = raw.split(separator: ",")
        guard parts.count == 3,
              let latitude = Double(parts[0]),
              let longitude = Double(parts[1]),
              let mode = CoordinateMode(rawValue: String(parts[2]))
        else { return nil }
        let name = preferences.string(forKey: Self.lastTargetKey + ".name") ?? "上次位置"
        return Place(name: name,
                     coordinate: SimCoordinate(latitude: latitude, longitude: longitude, mode: mode))
    }

    /// 崩溃恢复卡上的「继续上次位置」：重新把那个坐标推给设备。
    public func resumeLastTarget() async {
        guard let place = lastTarget else { return }
        selectedPlace = place
        await session.startFixed(place)
        if session.state.isActive {
            activePlaceName = place.displayTitle
        }
    }

    /// 崩溃恢复卡上的「已经恢复了」：只把提示清掉，不动设备。
    public func dismissCrashRecovery() {
        previousCrash = nil
        clearLastTarget()
    }

    /// 已模拟中、且选中点与当前模拟点不是同一个位置 → 主按钮显示「更换模拟位置」。
    public var isSimulatingSelection: Bool {
        guard session.state.isActive, let place = selectedPlace else { return false }
        // 会话激活但拿不到当前点：按「可更换」处理，别把按钮锁死
        guard let current = session.current else { return true }
        return GeoMath.distance(from: current.deviceCoordinate,
                                to: place.coordinate.deviceCoordinate) > 5
    }

    // MARK: 路线编排

    /// 「重连」：清掉端口负面缓存再重新体检。
    /// 设备重启后 RSD 端口会换一个，旧端口的失败记录不该继续挡路。
    public func retryConnect() async {
        RSDTunnel.clearDeadCache()
        TraceLog.step("重连：已清空端口负面缓存，重新体检")
        await runConnectionCheck()
    }

    public func addSelectionToRoute() {
        guard let place = selectedPlace else { return }
        routePoints.append(RoutePoint(place: place))
        clearRoutePreview()
    }

    /// 路线模式下直接在地图上取点：先按坐标占位，再异步反查地名替换掉。
    public func addRoutePoint(at coordinate: CLLocationCoordinate2D) {
        let sim = SimCoordinate(latitude: coordinate.latitude,
                                longitude: coordinate.longitude,
                                mode: recommendedMode(for: coordinate))
        let point = RoutePoint(place: Place(name: "地图点 \(routePoints.count + 1)",
                                           detail: sim.formatted(5),
                                           coordinate: sim))
        routePoints.append(point)
        clearRoutePreview()
        routeError = nil

        Task { [weak self] in
            guard let self else { return }
            let enriched = await geocoding.reverse(sim)
            guard let index = routePoints.firstIndex(where: { $0.id == point.id }) else { return }
            routePoints[index] = RoutePoint(
                id: point.id,
                place: Place(id: point.place.id,
                             name: enriched.name,
                             detail: enriched.detail,
                             coordinate: sim)
            )
        }
    }

    public func removeRoutePoint(_ id: UUID) {
        routePoints.removeAll { $0.id == id }
        clearRoutePreview()
    }

    public func moveRoutePoint(from source: IndexSet, to destination: Int) {
        routePoints.move(fromOffsets: source, toOffset: destination)
        clearRoutePreview()
    }

    public func clearRoute() {
        routePoints = []
        clearRoutePreview()
    }

    public func buildRoutePreview() async {
        guard routePoints.count >= 2 else {
            routeError = RouteBuildError.notEnoughPoints.localizedDescription
            return
        }
        isBuildingRoute = true
        routeError = nil
        defer { isBuildingRoute = false }

        let coordinates = routePoints.map { $0.place.coordinate }
        do {
            switch routeKind {
            case .straightLine:
                previewPaths = [try RouteBuilder.straightLine(points: coordinates)]
            case .walking:
                previewPaths = try await RouteBuilder.roadRoutes(points: coordinates,
                                                                kind: .walking,
                                                                transportType: .walking)
            case .driving:
                previewPaths = try await RouteBuilder.roadRoutes(points: coordinates,
                                                                kind: .driving,
                                                                transportType: .automobile)
            }
            selectedRouteIndex = 0
        } catch {
            routeError = error.localizedDescription
            clearRoutePreview()
        }
    }

    /// 清空候选路线（改动路线点、切规划方式时都会把旧预览作废）。
    public func clearRoutePreview() {
        previewPaths = []
        selectedRouteIndex = 0
    }

    /// 切换到第 index 条候选路线：地图高亮、指标、「开始模拟」跟着换。
    public func selectRoute(at index: Int) {
        guard previewPaths.indices.contains(index), index != selectedRouteIndex else { return }
        selectedRouteIndex = index
    }

    public func startRoute() async {
        if previewPath == nil { await buildRoutePreview() }
        guard let path = previewPath else { return }
        await session.startRoute(path: path, kind: routeKind, speed: speedSetting)
    }

    public func saveCurrentRoute() {
        guard let path = previewPath else { return }
        let name = routePoints.first?.place.displayTitle ?? "路线"
        favourites.saveRoute(name: "→ \(name)", points: path.coordinates, kind: routeKind)
    }

    public func loadSavedRoute(_ route: SavedRoute) {
        routeKind = route.kind
        routePoints = route.points.map { coordinate in
            RoutePoint(place: Place(name: coordinate.formatted(4), detail: "", coordinate: coordinate))
        }
        previewPaths = [RoutePath(coordinates: route.points)]
        selectedRouteIndex = 0
        showRoutePanel = true
    }

    // MARK: 会话控制

    public func stopAndRestore() async {
        await session.stopAndRestore()
        activePlaceName = nil
        clearLastTarget()
    }

    public func togglePause() {
        switch session.state {
        case .route:
            session.pause()
        case .paused:
            session.resume()
        default:
            break
        }
    }

    /// 连接体检。**边跑边出内容** —— 真机日志里出现过「诊断日志一直是（未生成）」，
    /// 因为整段内容要等 RSD 探测（58 秒）跑完才赋值，中途闪退就什么都没留下。
    /// v1.0.37 起每完成一段就 publish 一次，崩了也能看到已经查到的部分。
    public func runConnectionCheck() async {
        guard !isCheckingConnection else {
            TraceLog.step("体检：上一次还在跑，忽略这次重复请求")
            return
        }
        isCheckingConnection = true
        defer { isCheckingConnection = false; progressText = "" }

        var lines: [String] = []
        func flush() { diagnostics = lines.joined(separator: "\n") }

        lines.append("IDevice.framework：\(IDeviceFFI.shared.isAvailable ? "已加载" : "不可用")")
        if IDeviceFFI.shared.isAvailable {
            lines.append(IDeviceFFI.shared.capabilityReport())
        } else if !IDeviceFFI.shared.failureDetail.isEmpty {
            lines.append("加载诊断：")
            lines.append(IDeviceFFI.shared.failureDetail)
        }
        lines.append("配对记录：\(pairingRecord?.summary ?? "未导入")")
        lines.append("链路：mDNS + RPPairing（CoreDeviceProxy / 经典 lockdown 已移除；回环 VPN 只当 10.7.0.1 地址用）")
        flush()

        if let here = userLocation.coordinate {
            lines.append("当前位置（实时）：\(String(format: "%.5f, %.5f", here.latitude, here.longitude))")
        } else if let error = userLocation.errorText {
            lines.append("当前位置：\(error)")
        } else {
            lines.append("当前位置：未定位")
        }
        flush()

        progressText = "正在探测本机端口…"
        let selfState = await tunnel.probe()
        lines.append("地址顺序：回环 VPN \(TunnelController.loopbackGateway)（优先）→ 本机回环 127.0.0.1 → 设备局域网地址")
        lines.append("  · 探测结果：\(selfState.label)")
        flush()

        // iOS 17+ 关键一步：设备靠 mDNS 广播 remotepairing 端口，不走固定端口。
        // 这里把广播和真实建链结果都打出来，用户一键复制就能定位问题。
        progressText = "正在浏览 remotepairing 广播…"
        let peers = await Task.detached(priority: .userInitiated) {
            RemotePairingBrowser.discover()
        }.value
        if peers.isEmpty {
            lines.append("remotepairing 广播：没搜到（_remotepairing._tcp）")
        } else {
            lines.append("remotepairing 广播：\(peers.count) 个")
            for peer in peers.prefix(4) {
                let txt = peer.txtSummary.isEmpty ? "" : " [\(peer.txtSummary)]"
                lines.append("  · \(peer.display)\(txt)")
            }
        }
        flush()

        if let record = pairing.load() {
            progressText = "正在建 RSD 隧道（最多 16 秒，端口预检后才会进 FFI）…"
            lines.append("RSD：开始建隧道（预算 16 秒，端口先预检）")
            flush()
            let hostname = preferences.string(forKey: "wrappin.host.name") ?? "Gnoix"
            let rsdLines = await Task.detached(priority: .userInitiated) {
                let report = RSDProbe.run(pairing: record.data,
                                          host: "127.0.0.1",
                                          port: 62_078,
                                          hostname: hostname)
                var out: [String] = ["RSD：\(report.ok ? "隧道已建立" : "未建立")"]
                out.append(contentsOf: report.lines.map { "  \($0)" })
                return out
            }.value
            lines.append(contentsOf: rsdLines)
        } else {
            lines.append("RSD：未导入配对文件，跳过")
        }
        flush()

        // v1.0.24：TCP 探测丢到后台，避免点「刷新」时界面僵住。
        progressText = "正在探测本机 49152 / 62078…"
        let ports = await Task.detached(priority: .userInitiated) { () -> (ok: Bool, reason: String, ok2: Bool, reason2: String) in
            let link = LinkProbe.canConnect(host: "127.0.0.1", port: 49_152, timeout: 1.0)
            let lockdown = LinkProbe.canConnect(host: "127.0.0.1", port: 62_078, timeout: 1.0)
            return (link.ok, link.reason, lockdown.ok, lockdown.reason)
        }.value
        lines.append("127.0.0.1:49152：\(ports.ok ? "可达" : ports.reason)")
        lines.append("127.0.0.1:62078：\(ports.ok2 ? "可达" : ports.reason2)")
        lines.append("会话状态：\(session.state.label)")
        if let error = session.lastError { lines.append("最近错误：\(error)") }
        lines.append("上次连接步骤：\(TraceLog.lastLine ?? "无")")

        flush()
    }

    // MARK: 设置持久化

    public func persistPreferences() {
        preferences.set(coordinateMode.rawValue, forKey: "wrappin.coordinateMode.v2")
        preferences.set(scope.rawValue, forKey: "wrappin.searchScope")
        preferences.set(keepAliveEnabled, forKey: "wrappin.keepAlive")
    }

    public func string(for key: String) -> String {
        preferences.string(forKey: key) ?? ""
    }

    public func setString(_ value: String, for key: String) {
        preferences.set(value, forKey: key)
    }

    public func bool(for key: String, default fallback: Bool = false) -> Bool {
        if preferences.object(forKey: key) == nil { return fallback }
        return preferences.bool(forKey: key)
    }

    public func setBool(_ value: Bool, for key: String) {
        preferences.set(value, forKey: key)
    }

    // MARK: 回环 VPN 提示（v1.0.49）

    /// 会话失败时调：文案里带「回环 / 端口 / 隧道」线索，且网关实测不通，就弹提示面板。
    ///
    /// 为什么不只看文案：v1.0.43 之后 RSD 会依次试三个地址，失败文案里必然含「回环」，
    /// 但失败也可能是别的原因（配对文件坏、宿主没广播）。所以这里补一次 `10.7.0.1` 实测，
    /// 网关真通就不弹，避免瞎打扰。
    public func noteLoopbackFailure(_ message: String) async {
        guard !showLoopbackPrompt else { return }
        let looksLikeLoopback = message.contains("回环")
            || message.contains("62078") || message.contains("49152")
            || message.contains("utun") || message.contains("隧道")
            || message.contains(TunnelController.loopbackGateway)
        guard looksLikeLoopback else { return }

        let probe = await tunnel.probeLoopbackGateway()
        loopbackProbeText = probe.headline
        logger.log("[WrapPin] 回环 VPN 提示：\(probe.headline)", level: .info, tag: "tunnel")
        // 网关是通的（说明开关已开），失败另有原因 —— 别弹这个面板
        guard !probe.reachable else { return }

        TraceLog.step("提示：回环 VPN 未就绪，弹面板等用户打开")
        tunnelJumpError = nil
        showTunnelSuccess = false
        showLoopbackPrompt = true

        // v1.0.50：蜂窝网络下直接跳到隧道 App（对齐上游「如果是流量直接跳转」），
        // 用户连完回来由 scenePhase 触发 afterReturnFromTunnel() 再判一次；
        // 拉不起来就在面板里显示「无法打开所选隧道应用」。
        if isOnCellular {
            let opened = await openTunnelApp()
            if !opened { tunnelJumpError = Self.tunnelJumpFailureText }
        }
    }

    /// 图3 那句红字（上游原文）。
    static let tunnelJumpFailureText = "无法打开所选隧道应用。请确认它已安装，并支持应用跳转链接。"

    /// 拉起设置里选中的隧道 App。返回 false 表示 scheme 打不开（没装 / 不支持）。
    @discardableResult
    public func openTunnelApp() async -> Bool {
        guard let url = tunnelJumpApp.jumpURL else { return false }
        let opened = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            UIApplication.shared.open(url, options: [:]) { ok in continuation.resume(returning: ok) }
        }
        logger.log("[WrapPin] 隧道跳转 \(tunnelJumpApp.title)：\(opened ? "已拉起" : "打不开")",
                   level: .info, tag: "tunnel")
        if opened {
            tunnelJumpError = nil
            pendingReturnFromTunnel = true
            TraceLog.step("隧道跳转：已拉起 \(tunnelJumpApp.title)，等待用户返回")
        } else {
            tunnelJumpError = Self.tunnelJumpFailureText
            TraceLog.step("隧道跳转：\(tunnelJumpApp.title) 打不开（\(url.absoluteString)）")
        }
        return opened
    }

    /// 「安装 <App>」按钮。
    public func installTunnelApp() {
        guard let url = tunnelJumpApp.installURL else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    /// 从隧道 App 回到插件前台后调用：重探网关 + **真的连一次**，通了就关面板。
    ///
    /// v1.0.51 两个修正：
    ///   ① 判据从「10.7.0.1 端口通不通」改成「会话能不能起来」—— 用户选的隧道 App
    ///      未必是 LocalDevVPN，网关地址也就未必是 10.7.0.1，端口探测只能当提示；
    ///   ② 回来必须自动跑（v1.0.50 只挂了 scenePhase，宿主是 UIKit 时它不会变，等于没触发），
    ///      RootView 现在同时监听 `didBecomeActiveNotification`。
    public func afterReturnFromTunnel() async {
        guard pendingReturnFromTunnel else { return }
        pendingReturnFromTunnel = false

        isCheckingLoopback = true
        defer { isCheckingLoopback = false }

        let probe = await tunnel.probeLoopbackGateway()
        loopbackProbeText = Self.stamped(probe.headline)
        logger.log("[WrapPin] 返回后复检：\(probe.headline)", level: .info, tag: "tunnel")
        TraceLog.step("返回后复检：\(probe.headline)")

        // 端口负面缓存先清掉：设备重启/隧道重连后 RSD 端口会换，旧失败记录会挡住重连
        RSDTunnel.clearDeadCache()
        if selectedPlace != nil {
            await startFixedAtSelection()
            if session.state.isActive {
                tunnelJumpError = nil
                showLoopbackPrompt = false
                presentTunnelSuccessIfCellular()
                TraceLog.step("返回后复检：模拟定位已就绪")
                return
            }
        }

        if probe.reachable {
            tunnelJumpError = nil
            showLoopbackPrompt = false
        } else if !showLoopbackPrompt {
            // 没连上：面板留着（蜂窝场景就是图2 的「请暂时关闭蜂窝网络」）
            showLoopbackPrompt = true
        }
    }

    /// 蜂窝下连上了才弹上游图2 那张「现在可以重新开启蜂窝网络」。
    /// 面板刚关掉就换一张 sheet 会撞车，所以晚一拍再弹。
    private func presentTunnelSuccessIfCellular() {
        guard isOnCellular else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 380_000_000)
            showTunnelSuccess = true
        }
    }

    /// 检测结果前面加时间戳：用户能一眼看出「确实又跑了一次」。
    private static func stamped(_ text: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return "\(formatter.string(from: Date())) · \(text)"
    }

    /// 面板里的「重新检查」：清缓存 → 探端口 → **再真连一次**，通了就自动关面板。
    @discardableResult
    public func retryLoopbackGateway() async -> Bool {
        isCheckingLoopback = true
        defer { isCheckingLoopback = false }

        RSDTunnel.clearDeadCache()
        loopbackProbeText = "正在检测 \(TunnelController.loopbackGateway)…"
        let probe = await tunnel.probeLoopbackGateway()
        loopbackProbeText = Self.stamped(probe.headline)

        if selectedPlace != nil {
            await startFixedAtSelection()
            if session.state.isActive {
                tunnelJumpError = nil
                showLoopbackPrompt = false
                presentTunnelSuccessIfCellular()
                return true
            }
        }
        if probe.reachable {
            tunnelJumpError = nil
            showLoopbackPrompt = false
            return true
        }
        return false
    }
}
