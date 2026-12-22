//
//  LocationSession.swift
//  WrapPinLocation
//
//  定位会话状态机 + 路线推进器。
//
//  与 WrapPin 的对应关系：
//    LocationSession      ← LocalDeviceSessionCoordinator + WalkingSimulationController
//    setLocation 每秒一次   ← 「The iPhone did not confirm updating the location in time.」
//    stopAndRestore       ← 「Stop and restore real location」
//    moveTo（活动会话中换点）← 「Move an active location session to a newly selected place
//                              without restarting the whole connection flow.」
//

import Foundation
import CoreLocation
import Combine
import GnoixPluginKit

@MainActor
public final class LocationSession: ObservableObject {

    // MARK: 依赖

    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging
    private let tunnel: TunnelController
    private let pairingStore: PairingStore
    private let keepAlive = BackgroundKeepAlive()

    private var link: DeviceLink?
    private var ticker: Timer?
    private var routePath: RoutePath?
    private var travelled: Double = 0
    private var speed: SpeedSetting = SpeedSetting(preset: .normal)
    private var routeKind: RouteKind = .straightLine
    private var lastSent: SimCoordinate?
    private var lastTick: Date = Date()

    // MARK: 状态

    @Published public private(set) var state: SessionState = .idle
    @Published public private(set) var current: SimCoordinate?
    @Published public private(set) var heading: Double = 0
    @Published public private(set) var routeProgress: Double = 0
    @Published public private(set) var remainingMeters: Double = 0
    @Published public private(set) var eta: TimeInterval?
    @Published public private(set) var lastError: String?
    @Published public private(set) var tunnelState: TunnelState = .unknown
    @Published public private(set) var isLinkConnected: Bool = false

    public var currentSpeed: SpeedSetting { speed }
    public var currentRouteKind: RouteKind { routeKind }
    public var hasRoute: Bool { routePath != nil }
    public var canKeepAliveInBackground: Bool { keepAlive.isAvailable }

    public init(preferences: GnoixPreferencesProviding,
                logger: GnoixLogging,
                tunnel: TunnelController,
                pairingStore: PairingStore) {
        self.preferences = preferences
        self.logger = logger
        self.tunnel = tunnel
        self.pairingStore = pairingStore
    }

    // MARK: 定点模拟

    public func startFixed(_ place: Place) async {
        guard !state.isBusy else { return }
        guard let pairing = pairingStore.load() else {
            fail("请先导入或生成 RPPairing 配对记录")
            return
        }

        state = .preparing("正在准备通道…")
        lastError = nil
        routePath = nil
        routeProgress = 0

        let tunnelState = await tunnel.ensureReady()
        self.tunnelState = tunnelState
        guard tunnelState.isReady else {
            fail("回环通道未就绪：\(tunnelState.label)")
            return
        }

        state = .preparing("正在建立安全会话…")
        do {
            TraceLog.step("会话：开始建立安全会话")
            let session = try await connectLink(pairing: pairing)
            link = session
            isLinkConnected = true
            traceWrite(place.coordinate, label: "会话：写入定点坐标")
            try session.setLocation(place.coordinate)
            lastSent = place.coordinate
            current = place.coordinate
            heading = 0
            state = .fixed(place.coordinate)
            startKeepAliveIfNeeded()
            logger.log("[WrapPin] 定点模拟已启动：\(place.displayTitle)", level: .info, tag: "session")
        } catch {
            fail(error.localizedDescription)
        }
    }

    // MARK: 路线模拟

    public func startRoute(path: RoutePath, kind: RouteKind, speed: SpeedSetting) async {
        guard !state.isBusy else { return }
        guard !path.isEmpty else {
            fail(RouteBuildError.notEnoughPoints.localizedDescription)
            return
        }
        guard let pairing = pairingStore.load() else {
            fail("请先导入或生成 RPPairing 配对记录")
            return
        }

        state = .preparing("正在准备路线…")
        lastError = nil

        let tunnelState = await tunnel.ensureReady()
        self.tunnelState = tunnelState
        guard tunnelState.isReady else {
            fail("回环通道未就绪：\(tunnelState.label)")
            return
        }

        do {
            let session = try await connectLink(pairing: pairing)
            link = session
            isLinkConnected = true

            guard let start = path.position(at: 0)?.coordinate else {
                throw RouteBuildError.notEnoughPoints
            }
            try session.setLocation(start)

            routePath = path
            routeKind = kind
            self.speed = speed.clamped
            travelled = 0
            current = start
            heading = path.position(at: 0)?.bearing ?? 0
            remainingMeters = path.totalDistance
            eta = path.eta(from: 0, metersPerSecond: self.speed.metersPerSecond)
            routeProgress = 0
            state = .route(kind: kind, progress: 0)

            startTicker()
            startKeepAliveIfNeeded()
            logger.log("[WrapPin] \(kind.title)模拟已启动，全程 \(Int(path.totalDistance))m", level: .info, tag: "session")
        } catch {
            fail(error.localizedDescription)
        }
    }

    // MARK: 运行中操作

    /// 活动会话中直接换点，不重建连接（对应 WrapPin 的 active location updated）。
    public func moveTo(_ place: Place) {
        guard state.isActive, let link else { return }
        do {
            traceWrite(place.coordinate, label: "会话：活动会话换点")
            try link.setLocation(place.coordinate)
            lastSent = place.coordinate
            current = place.coordinate
            routePath = nil
            stopTicker()
            state = .fixed(place.coordinate)
            logger.log("[WrapPin] 活动会话换点：\(place.displayTitle)", level: .info, tag: "session")
        } catch {
            lastError = error.localizedDescription
            logger.log("[WrapPin] 换点失败：\(error.localizedDescription)", level: .error, tag: "session")
        }
    }

    public func setSpeed(_ speed: SpeedSetting) {
        self.speed = speed.clamped
        if let path = routePath {
            eta = path.eta(from: travelled, metersPerSecond: self.speed.metersPerSecond)
        }
    }

    public func pause() {
        guard case .route(let kind, let progress) = state else { return }
        stopTicker()
        state = .paused(current ?? SimCoordinate(latitude: 0, longitude: 0))
        logger.log("[WrapPin] 路线暂停 @\(Int(progress * 100))%，\(kind.title)", level: .info, tag: "session")
    }

    public func resume() {
        guard case .paused = state, routePath != nil else { return }
        state = .route(kind: routeKind, progress: routeProgress)
        startTicker()
    }

    /// 停止并恢复真实位置。等价于 WrapPin 的 Stop & Restore。
    ///
    /// v1.0.33：以前 `link.clearLocation()` 直接在主线程上 await —— 而它是阻塞调用
    /// （DTX 停止帧要等设备回包）。设备不回，主线程就冻在 `.restoring` 这一屏，
    /// 界面永远显示「正在恢复真实位置…」。现在整段丢到后台线程，
    /// 主线程只 await 结果，且链路层自带超时，状态一定会落到 idle / failed。
    public func stopAndRestore() async {
        if case .idle = state, link == nil { return }
        state = .restoring
        stopTicker()
        keepAlive.stop()

        let closing = link
        link = nil
        isLinkConnected = false
        let failure = await Self.closeInBackground(closing)

        current = nil
        lastSent = nil
        routePath = nil
        travelled = 0
        routeProgress = 0
        remainingMeters = 0
        eta = nil

        if let failure {
            // 恢复失败时保留错误，让用户能重试而不是静默认为已恢复
            fail("恢复真实位置失败：\(failure)")
        } else {
            state = .idle
            logger.log("[WrapPin] 已请求恢复真实位置", level: .info, tag: "session")
        }
    }

    /// 清位置 + 断链都跑在后台线程：两个都是阻塞调用，不能占着主线程。
    private static func closeInBackground(_ link: DeviceLink?) async -> String? {
        guard let link else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: String?
                do {
                    try link.clearLocation()
                } catch {
                    failure = error.localizedDescription
                }
                link.disconnect()
                continuation.resume(returning: failure)
            }
        }
    }

    public func reset() {
        stopTicker()
        keepAlive.stop()
        link?.disconnect()
        link = nil
        isLinkConnected = false
        state = .idle
        current = nil
        lastError = nil
    }

    // MARK: 推进

    private func startTicker() {
        stopTicker()
        lastTick = Date()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func tick() {
        guard let path = routePath, let link else { return }
        let now = Date()
        let delta = max(0, min(5, now.timeIntervalSince(lastTick)))
        lastTick = now

        travelled += speed.metersPerSecond * delta
        guard let position = path.position(at: travelled) else { return }

        // 位置变化小于 1m 时不必打扰设备
        if let last = lastSent, GeoMath.distance(from: last, to: position.coordinate) < 1.0 {
            updateMetrics(path: path)
            return
        }

        do {
            try link.setLocation(position.coordinate)
            lastSent = position.coordinate
            current = position.coordinate
            heading = position.bearing
            updateMetrics(path: path)
        } catch {
            // 断链一次后尝试重连，失败则终止会话
            logger.log("[WrapPin] 位置下发失败：\(error.localizedDescription)", level: .warn, tag: "session")
            Task { await recoverLink(reason: error.localizedDescription) }
        }
    }

    private func updateMetrics(path: RoutePath) {
        let progress = path.totalDistance > 0 ? min(1, travelled / path.totalDistance) : 1
        routeProgress = progress
        remainingMeters = path.remaining(from: travelled)
        eta = path.eta(from: travelled, metersPerSecond: speed.metersPerSecond)

        if travelled >= path.totalDistance {
            stopTicker()
            state = .fixed(current ?? SimCoordinate(latitude: 0, longitude: 0))
            logger.log("[WrapPin] 路线已到达终点", level: .info, tag: "session")
            return
        }
        state = .route(kind: routeKind, progress: progress)
    }

    private func recoverLink(reason: String) async {
        guard let pairing = pairingStore.load() else {
            fail(reason)
            return
        }
        link?.disconnect()
        link = nil
        do {
            let session = try await connectLink(pairing: pairing)
            link = session
            isLinkConnected = true
            lastSent = nil
            logger.log("[WrapPin] 链路已重连", level: .info, tag: "session")
        } catch {
            fail("连接中断且重连失败：\(error.localizedDescription)")
        }
    }

    // MARK: 连接

    private func connectLink(pairing: PairingRecord) async throws -> DeviceLink {
        let stored = preferences.string(forKey: "wrappin.link.kind")
        let preferred = stored.flatMap(DeviceLinkKind.init(rawValue:)) ?? .rsd
        let link = AutoDeviceLink(preferring: preferred)
        let hostname = preferences.string(forKey: "wrappin.host.name") ?? "Gnoix"
        TraceLog.step("链路：偏好 \(preferred.rawValue)，配对 \(pairing.data.count) 字节")

        // FFI 调用是阻塞的，放到后台线程，避免卡住主线程（对应 WrapPin 的 timeout 保护）
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    // 端口由 AutoDeviceLink 按实际链路决定（DVT→49152，其余→62078）
                    try link.connect(pairing: pairing.data,
                                     host: TunnelController.loopbackHost,
                                     port: TunnelController.lockdownPort,
                                     hostname: hostname)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return link
    }

    // MARK: 后台保活

    private func startKeepAliveIfNeeded() {
        guard preferences.bool(forKey: "wrappin.keepAlive") else { return }
        keepAlive.start(logger: logger)
    }

    /// 把「界面上的坐标」和「真正写进设备的坐标」一起记进轨迹。
    ///
    /// v1.0.34：以前只记前者，所以日志里永远只有地图上的 GCJ-02 值，
    /// 出现「定位偏了 500 米」时没法判断到底是换算错了还是本来就没换算。
    private func traceWrite(_ coordinate: SimCoordinate, label: String) {
        let device = coordinate.deviceCoordinate
        let modeText = coordinate.mode == .gcj02 ? "GCJ-02 反算" : "WGS84 原样"
        TraceLog.step("\(label) \(coordinate.formatted(5))（\(modeText)）→ 设备 \(device.formatted(5))")
    }

    private func fail(_ message: String) {
        lastError = message
        state = .failed(message)
        stopTicker()
        keepAlive.stop()
        logger.log("[WrapPin] 会话失败：\(message)", level: .error, tag: "session")
    }
}

// MARK: - 后台保活

/// 用 CoreLocation 的持续定位更新把进程留在后台（WrapPin 用「Always」权限做同样的事）。
/// 注意：插件不能修改宿主 Info.plist，若宿主没声明定位用途说明，请求权限会直接崩溃，
/// 所以这里先检查 key 是否存在，缺失时静默禁用该功能。
final class BackgroundKeepAlive: NSObject, CLLocationManagerDelegate {

    private let manager = CLLocationManager()
    private var active = false
    private var logger: GnoixLogging?

    var isAvailable: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") != nil
    }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start(logger: GnoixLogging?) {
        guard isAvailable else {
            logger?.log("[WrapPin] 宿主未声明定位用途，后台保活不可用（前台模拟不受影响）", level: .warn, tag: "keepalive")
            return
        }
        guard !active else { return }
        self.logger = logger
        manager.requestAlwaysAuthorization()
        if #available(iOS 9.0, *) { manager.allowsBackgroundLocationUpdates = true }
        manager.startUpdatingLocation()
        active = true
        logger?.log("[WrapPin] 后台保活已开启", level: .info, tag: "keepalive")
    }

    func stop() {
        guard active else { return }
        manager.stopUpdatingLocation()
        if #available(iOS 9.0, *) { manager.allowsBackgroundLocationUpdates = false }
        active = false
        logger?.log("[WrapPin] 后台保活已停止", level: .info, tag: "keepalive")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // 只为保活，不记录、不上报任何真实坐标（与 WrapPin 的隐私承诺一致）
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        logger?.log("[WrapPin] 保活定位失败：\(error.localizedDescription)", level: .warn, tag: "keepalive")
    }
}
