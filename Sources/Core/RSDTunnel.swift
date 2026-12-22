//
//  RSDTunnel.swift
//  WrapPinLocation
//
//  走 RSD 的定位模拟链路（iOS 17+ 唯一可行的路）。
//
//  完整链路（两条路线共用后半段）：
//
//   路线 A（默认，v1.0.11 起）：CoreDeviceProxy，不依赖 mDNS
//      lockdown provider(10.7.0.1:62078) + Marco/Polo 保活
//      tunnel_create_usb(provider)          → adapter + handshake
//
//   路线 B（兜底）：mDNS + RPPairing
//      Bonjour 找 _remotepairing._tcp      → 拿到动态端口
//      tunnel_create_rppairing(该端口)      → adapter + handshake（RSD 隧道）
//
//   共用后半段：
//      rsd_get_services(handshake)          → 服务清单（含端口）
//      ① com.apple.dt.simulatelocation      → adapter_connect + 裸命令帧
//      ② com.apple.instruments.dtservicehub → adapter_connect + DTX（v1.0.16）
//         → com.apple.instruments.server.services.LocationSimulation
//         → simulateLocationWithLatitude:longitude: / stopLocationSimulation
//
//  裸命令帧格式（老路径，与 go-ios / libimobiledevice 一致）：
//      [uint32 BE 命令] [uint32 BE 长度] [utf8 载荷]
//      命令 0 = 设置位置，载荷 "纬度,经度"
//      命令 1 = 清除模拟，载荷为空
//
//  真机 v1.0.15 的 85 个服务清单证明 iOS 17 上只有 ②（且不带 [remoteXPC]），
//  所以 DTX 现在是主路径；① 仅作旧系统兼容。详见 DTXSession.swift。
//

import Foundation
import Darwin

// MARK: - 隧道

/// 一条已经建立好的 RSD 隧道。
public final class RSDTunnel {

    public struct Service {
        public var name: String
        public var port: UInt16
        public var remoteXPC: Bool
        public var entitlement: String
    }

    private(set) var symbols: IDeviceSymbols
    public private(set) var adapter: UnsafeMutableRawPointer?
    public private(set) var handshake: UnsafeMutableRawPointer?
    public private(set) var endpointText = ""
    public private(set) var services: [Service] = []
    /// 建链过程的人话记录，失败时拼进错误文案。
    public internal(set) var notes: [String] = []

    /// CoreDeviceProxy 路线用的 Marco/Polo 保活（RPPairing 路线为 nil）
    var heartbeat: HeartbeatKeeper?
    /// provider 只保引用不释放：失败路径上 Rust Drop 会 abort
    var retainedProvider: UnsafeMutableRawPointer?

    private let ffi = IDeviceFFI.shared

    init(symbols: IDeviceSymbols,
         adapter: UnsafeMutableRawPointer,
         handshake: UnsafeMutableRawPointer,
         endpointText: String) {
        self.symbols = symbols
        self.adapter = adapter
        self.handshake = handshake
        self.endpointText = endpointText
    }

    // MARK: 建立

    /// 自动发现端口并建隧道。失败时返回 nil，原因写在 `lastFailure`。
    public static var lastFailure: String = ""

    // MARK: 连接控制（v1.0.37）

    /// 一次建链的硬预算。真机日志（20261222_112005）里这条路跑了 58 秒还没结束，
    /// 用户看到的就是「一直卡着建立」。现在超过预算就带着已有线索收工。
    /// v1.0.38：12 → 16。真机上撞到没监听的端口时，FFI 要 11 秒才回 RST，
    /// 12 秒只够试 1 个；给到 16 秒才能试第 2 个，又不至于让用户等太久。
    private static let budget: TimeInterval = 16

    /// 串行化：同一时刻只允许一条连接在跑，但**后来的排队等**，不直接拒。
    ///
    /// v1.0.37 用的是「有人在跑就返回 nil」，真机日志（20261222_115637）里立刻炸了：
    /// 体检正在跑那次 11 秒的 FFI 调用，用户这时点「开始模拟」，
    /// 直接被拒 → `RSD：已有连接在进行中，忽略重复请求` → 会话报错。
    /// 现在改成信号量排队（最多等 30 秒），体检占着锁时真正要用的那次会等到它结束。
    /// FFI 不是线程安全的，所以串行必须保留，只是不该把请求丢掉。
    private static let gate = DispatchSemaphore(value: 1)

    private static func beginOpening(waiting seconds: TimeInterval = 30) -> Bool {
        gate.wait(timeout: .now() + seconds) == .success
    }

    private static func endOpening() {
        gate.signal()
    }

    /// 单次连接里最多叫几次 FFI。
    /// 真机上 `tunnel_create_rppairing` 撞到「假接受」的端口要 11 秒才 RST，
    /// 9 个候选就是 99 秒 —— 上限压到 2 次，配合 16 秒预算才可控。
    private static let maxFFIAttempts = 2
    private static var ffiAttempts = 0

    /// 已经证实「连上去立刻被 RST」的端口，短时间内不再重复试。
    /// v1.0.38：300 → 60 秒。体检刚把端口标死、用户紧接着点「开始模拟」时，
    /// 5 分钟的缓存会让这次连接直接秒失败，体验上像「坏了」。
    /// 一分钟够挡掉连续重试，又不至于把刚活过来的端口一直挡在门外。
    private static let deadLock = NSLock()
    private static var deadSince: [String: Date] = [:]
    private static let deadTTL: TimeInterval = 60

    private static func recentlyDead(_ key: String) -> Bool {
        deadLock.lock()
        defer { deadLock.unlock() }
        guard let stamp = deadSince[key] else { return false }
        if Date().timeIntervalSince(stamp) > deadTTL {
            deadSince.removeValue(forKey: key)
            return false
        }
        return true
    }

    private static func markDead(_ key: String) {
        deadLock.lock()
        deadSince[key] = Date()
        deadLock.unlock()
    }

    /// 用户点「重连」时清掉负面缓存，给新广播一个机会。
    public static func clearDeadCache() {
        deadLock.lock()
        deadSince.removeAll()
        deadLock.unlock()
    }

    /// CoreDeviceProxy 兜底开关，默认关。
    ///
    /// 为什么默认关：崩溃栈（20261222_112005 的 CrashGuard 记录，signal 6 = abort）是
    ///   WrapPinLocation CoreDeviceTunnel.open → IDevice heartbeat_connect → abort
    /// 这个 abort 发生在 FFI 内部，Swift 的 do/catch 接不住，宿主进程直接没了。
    /// 也就是说「兜底」这条路一旦被走到，用户看到的就是闪退 —— 宁可明确报错。
    static var allowCoreDeviceProxy: Bool {
        UserDefaults.standard.bool(forKey: "wrappin.tunnel.allowCoreDeviceProxy")
    }

    public static func open(pairing: Data, hostname: String) -> RSDTunnel? {
        TraceLog.step("RSD：搜索设备 remotepairing 端口")
        let peers = RemotePairingBrowser.discover()
        return open(pairing: pairing, hostname: hostname, peers: peers)
    }

    /// 复用已经搜到的广播，避免重复 mDNS（诊断路径会先列广播再建隧道）。
    ///
    /// 顺序：**先 mDNS + RPPairing，最多 3 轮重扫**；CoreDeviceProxy 默认不走。
    /// 为什么 RPPairing 优先：我们手里是 RPPairing 配对文件，只有
    /// `tunnel_create_rppairing` 认它；CoreDeviceProxy 走的是经典 lockdownd 会话，
    /// 而经典会话要的是经典配对记录（HostID/RootCertificate 那套），我们并没有。
    public static func open(pairing: Data, hostname: String, peers: [RPPeer]) -> RSDTunnel? {
        lastFailure = ""

        guard beginOpening() else {
            lastFailure = "上一次连接 30 秒还没结束，已放弃这次请求"
            TraceLog.step("RSD：等前一次连接超时（30 秒），放弃这次请求")
            return nil
        }
        defer { endOpening() }
        ffiAttempts = 0

        guard let symbols = try? IDeviceFFI.shared.sharedSymbols() else {
            lastFailure = "IDevice.framework 符号不可用"
            return nil
        }

        let deadline = Date().addingTimeInterval(budget)
        var failures: [String] = []
        var current = peers

        // —— 路线 A：mDNS + RPPairing，最多 3 轮 ——
        // v1.0.37：以前是「失败一次 → 重新浏览一次 → 再失败就退 CoreDeviceProxy」。
        // 问题在于最后那步会 abort 宿主，而重扫这一轮其实常常能等到新鲜广播。
        // 现在把重扫做成最多 3 轮，配上端口预检（见 rppairing），单轮只要几百毫秒，
        // 三轮加起来也远小于原来的 58 秒。
        for round in 1...3 {
            if Date() > deadline {
                failures.append("路线 A：超过 \(Int(budget)) 秒预算，停止重试")
                TraceLog.step("RSD：超过时间预算，停止重试路线 A")
                break
            }
            if round > 1 {
                // 给 mDNS 一点时间把旧记录换掉（Bonjour 缓存 TTL 是 25 秒，
                // 但设备重新注册通常几百毫秒就能看到）
                Thread.sleep(forTimeInterval: 0.8)
                current = RemotePairingBrowser.discover(forceRefresh: true)
                TraceLog.step("RSD：第 \(round) 轮，重新浏览（\(current.count) 个广播）")
            }
            var rpFailure = ""
            if let made = rppairing(pairing: pairing, hostname: hostname,
                                    peers: current, symbols: symbols,
                                    deadline: deadline, failure: &rpFailure) {
                return made
            }
            if !rpFailure.isEmpty {
                failures.append(round == 1 ? rpFailure : "第 \(round) 轮：\n\(rpFailure)")
            }
        }

        // —— 路线 B：CoreDeviceProxy（默认关闭，见 allowCoreDeviceProxy 注释）——
        guard allowCoreDeviceProxy else {
            TraceLog.step("RSD：跳过 CoreDeviceProxy（默认禁用，避免宿主 abort）")
            failures.append("CoreDeviceProxy：已禁用。上次崩溃栈显示 heartbeat_connect 在 IDevice 内 abort(signal 6)，"
                            + "会把宿主进程直接带走，所以这条路默认不走。")
            lastFailure = failures.joined(separator: "\n\n")
            return nil
        }

        // v1.0.30：进来之前先花 1 秒探一下回环的 62078 通不通。
        // 不通就别进 —— `heartbeat_connect` 会在这条死 provider 上阻塞几十秒，
        // 而它返回时这次尝试早被放弃，v1.0.29 的闪退正是这么来的。
        let probe = LinkProbe.canConnect(host: TunnelController.loopbackHost,
                                         port: TunnelController.lockdownPort,
                                         timeout: 1.0)
        if !probe.ok {
            TraceLog.step("RSD：回环 62078 不通，跳过 CoreDeviceProxy（\(probe.reason)）")
            failures.append("CoreDeviceProxy：回环 \(TunnelController.loopbackHost):\(TunnelController.lockdownPort) 不通，未尝试（\(probe.reason)）")
            lastFailure = failures.joined(separator: "\n\n")
            return nil
        }

        TraceLog.step("RSD：改试 CoreDeviceProxy（限时 8 秒）")
        if let core = CoreDeviceTunnel.open(symbols: symbols,
                                           pairing: pairing,
                                           host: TunnelController.loopbackHost,
                                           port: TunnelController.lockdownPort,
                                           hostname: hostname) {
            TraceLog.step("RSD：隧道已建立（CoreDeviceProxy）")
            return core
        }
        if !CoreDeviceTunnel.lastFailure.isEmpty {
            failures.append("CoreDeviceProxy：\n" + CoreDeviceTunnel.lastFailure)
        }

        lastFailure = failures.joined(separator: "\n\n")
        return nil
    }

    private static func rppairing(pairing: Data,
                                  hostname: String,
                                  peers: [RPPeer],
                                  symbols: IDeviceSymbols,
                                  deadline: Date,
                                  failure: inout String) -> RSDTunnel? {
        let ffi = IDeviceFFI.shared
        guard let tunnel = symbols.tunnelCreateRPPairing else {
            failure = "宿主未导出 tunnel_create_rppairing"
            return nil
        }
        guard let pairingHandle = try? ffi.pairingHandle(from: pairing) else {
            failure = "配对文件解析失败"
            return nil
        }

        // 广播里的地址可能是别的设备，先把「本机自己的 IP」挑出来优先试：
        // 设备自己就是本机，只有连自己才能改自己的位置。
        let mine = LocalAddresses.ipv4()
        var seen = Set<String>()
        var attempts: [(host: String, port: UInt16, label: String)] = []
        let ordered = peers.sorted { lhs, rhs in
            let l = mine.contains(lhs.host) || lhs.host == "127.0.0.1"
            let r = mine.contains(rhs.host) || rhs.host == "127.0.0.1"
            return l && !r
        }
        for peer in ordered where peer.port != 0 {
            let isSelf = mine.contains(peer.host) || peer.host == "127.0.0.1"
            // v1.0.14：真机实测 127.0.0.1:<port> 会 ConnectionReset(54)，
            // 而 10.7.0.1:<port>（宿主回环通道反射）一次就通。先试回环通道。
            // v1.0.37：同一个 host:port 只试一次 —— 三个广播里常有两三个
            // 解析到同一个端口，重复试纯属浪费时间。
            let candidates: [(String, String)] = [
                (TunnelController.loopbackHost, "回环通道"),
                ("127.0.0.1", isSelf ? "本机回环" : "本机回环（未确认归属）")
            ]
            for (host, tag) in candidates {
                let key = "\(host):\(peer.port)"
                guard !seen.contains(key) else { continue }
                seen.insert(key)
                attempts.append((host, peer.port, "\(tag) · \(peer.name)"))
            }
            // sharedSockaddr 只填 IPv4，IPv6 链路本地塞进去会变成 0.0.0.0
            if !peer.host.isEmpty, peer.host.contains("."),
               peer.host != "127.0.0.1", peer.host != TunnelController.loopbackHost {
                let key = "\(peer.host):\(peer.port)"
                if !seen.contains(key) {
                    seen.insert(key)
                    attempts.append((peer.host, peer.port,
                                     (isSelf ? "本机地址" : "广播地址") + " · \(peer.name)"))
                }
            }
        }

        if attempts.isEmpty {
            failure = peers.isEmpty
                ? "mDNS：没有搜到 _remotepairing._tcp 广播"
                : "mDNS：搜到 \(peers.count) 个广播，但一个端口都没解析出来"
            TraceLog.step("RSD：\(failure)")
            return nil
        }

        var notes: [String] = []
        notes.append("mDNS：\(peers.count) 个广播（\(peers.map { $0.display }.joined(separator: "；"))）")

        for attempt in attempts {
            if Date() > deadline {
                notes.append("超过时间预算，剩余候选未试")
                TraceLog.step("RSD：超过时间预算，剩余 \(attempts.count) 个候选未试")
                break
            }
            let key = "\(attempt.host):\(attempt.port)"

            if recentlyDead(key) {
                notes.append("\(key)：刚确认没有监听，跳过")
                continue
            }

            // 进 FFI 之前先用 0.5 秒非阻塞 connect 探一次。
            // 注意（20261222_115637 实测）：回环隧道会**先合成 SYN-ACK**，
            // 所以 10.7.0.1:<port> 这类地址即使没人监听也会显示「可连」，
            // RST 要等反射到本机内核才回来。预检对 127.0.0.1（真实回环，
            // 拒绝是立即的）有效，对隧道地址只能算粗略过滤 —— 因此下面还压了
            // FFI 次数上限，避免被「假接受」拖到 11 秒 × 9 个候选。
            let reach = LinkProbe.canConnect(host: attempt.host, port: attempt.port, timeout: 0.5)
            if !reach.ok {
                markDead(key)
                TraceLog.step("RSD：\(key) 没有监听，跳过（\(reach.reason)）")
                notes.append("\(key)：\(reach.reason)")
                continue
            }

            if ffiAttempts >= maxFFIAttempts {
                notes.append("已试满 \(maxFFIAttempts) 个端口就停了 —— 真机上每个没监听的端口要耗约 11 秒，"
                             + "再往下试只是让用户干等。")
                TraceLog.step("RSD：已试满 \(maxFFIAttempts) 个端口，停止本轮")
                break
            }
            ffiAttempts += 1
            TraceLog.step("RSD：\(key) 可连，交给 FFI 建隧道（\(attempt.label)）")
            var adapter: UnsafeMutableRawPointer?
            var handshake: UnsafeMutableRawPointer?
            let error = ffi.sharedSockaddr(host: attempt.host, port: attempt.port) { sock, len in
                tunnel(sock, len, hostname, pairingHandle, nil, nil, &adapter, &handshake)
            }
            if let error {
                let detail = ffi.sharedDescribe(error) ?? "未知错误"
                notes.append("隧道 \(attempt.host):\(attempt.port) 失败：\(detail)")
                TraceLog.step("RSD：\(attempt.host):\(attempt.port) 失败 \(detail)")
                markDead(key)
                continue
            }
            guard let adapter, let handshake else {
                notes.append("隧道 \(attempt.host):\(attempt.port) 未返回句柄")
                markDead(key)
                continue
            }
            TraceLog.step("RSD：隧道已建立（\(attempt.label)）")
            let made = RSDTunnel(symbols: symbols,
                                 adapter: adapter,
                                 handshake: handshake,
                                 endpointText: "\(attempt.host):\(attempt.port)（\(attempt.label)）")
            made.notes = notes
            made.loadServices()
            return made
        }

        // 走到这里说明路线 A 没成功。真机日志（20261222_115637）显示：
        // 回环隧道会先「合成」SYN-ACK（所以预检显示可连），等真正反射到本机内核、
        // 发现没人在监听才回 RST —— 也就是说广播的端口全是死的。
        // 这个监听器是跟回环隧道一起建的，隧道重连过它就成了孤儿，只能靠重启设备重建。
        let portsText = Set(attempts.map { $0.port }).sorted().map(String.init).joined(separator: " / ")
        notes.append("设备广播的 RSD 端口（\(portsText)）全部无响应。"
                     + "这个监听器是跟回环隧道一起建立的，隧道重连过它就会失效 —— "
                     + "重启 iPhone 后再点「重连」；或先在 Gnoix 里断开、再连一次「回环 VPN」。")
        failure = notes.joined(separator: "\n")
        return nil
    }

    // MARK: 服务清单

    func loadServices() {
        guard let handshake, let getServices = symbols.rsdGetServices else {
            notes.append("宿主未导出 rsd_get_services")
            return
        }
        var arrayPtr: UnsafeMutablePointer<WPCRsdServiceArray>?
        let error = getServices(handshake, &arrayPtr)
        if let error {
            notes.append("rsd_get_services 失败：\(ffi.sharedDescribe(error) ?? "未知")")
            return
        }
        guard let arrayPtr else {
            notes.append("服务清单为空")
            return
        }
        defer { symbols.rsdFreeServices?(UnsafeMutableRawPointer(arrayPtr)) }

        let count = Int(arrayPtr.pointee.count)
        var list: [Service] = []
        list.reserveCapacity(count)
        for index in 0..<count {
            let raw = arrayPtr.pointee.services.advanced(by: index).pointee
            guard let namePtr = raw.name else { continue }
            list.append(Service(name: String(cString: namePtr),
                                port: raw.port,
                                remoteXPC: raw.uses_remote_xpc,
                                entitlement: raw.entitlement.map { String(cString: $0) } ?? "-"))
        }
        services = list
        TraceLog.step("RSD：服务 \(count) 个")
        notes.append("服务清单：\(count) 个")
    }

    /// 定位相关服务的人话摘要（诊断面板直接用）。
    public func locationServiceLines() -> [String] {
        let hits = services.filter { service in
            service.name.contains("location")
                || service.name.contains("simulate")
                || service.name == "com.apple.instruments.dtservicehub"
                || service.name.hasPrefix("com.apple.dt.")
        }
        if hits.isEmpty {
            return ["服务清单里没有 location / dt 相关项（共 \(services.count) 个）"]
        }
        return hits.map { service in
            "  \(service.name) : \(service.port)\(service.remoteXPC ? " (remoteXPC)" : "") ent=\(service.entitlement)"
        }
    }

    /// 完整服务清单（v1.0.14）。
    ///
    /// 真机已经证明 RPPairing 隧道能拿到 85 个服务，但没有
    /// `com.apple.dt.simulatelocation`——WrapPin 实际走的是 DVT service hub 里的
    /// `com.apple.instruments.server.services.LocationSimulation`。
    /// 要知道这台设备上 DVT hub 到底叫什么、是不是 remoteXPC，必须看全量清单。
    /// 放进「诊断日志」而不是轨迹（轨迹只有 80 行上限，会被刷掉）。
    public func allServiceLines() -> [String] {
        if services.isEmpty { return ["服务清单为空"] }
        return services.map { service in
            "  \(service.name) : \(service.port)\(service.remoteXPC ? " [remoteXPC]" : "")"
        }
    }

    public func port(of name: String) -> UInt16? {
        services.first(where: { $0.name == name && $0.port != 0 })?.port
    }

    /// 兜底：服务清单里没直接暴露该服务时，走「lockdownd over RSD」再问一次端口。
    /// iOS 17 上 lockdownd 也能通过 RSD 隧道访问，StartService 往往还能给出端口。
    public func startServiceViaLockdown(_ name: String) -> (port: UInt16, note: String) {
        guard let adapter, let handshake else { return (0, "lockdown 兜底：隧道未就绪") }
        guard let connectRSD = symbols.lockdowndConnectRSD else {
            return (0, "lockdown 兜底：宿主未导出 lockdownd_connect_rsd")
        }
        guard let startService = symbols.lockdowndStartService else {
            return (0, "lockdown 兜底：宿主未导出 lockdownd_start_service")
        }

        var client: UnsafeMutableRawPointer?
        let connectError = connectRSD(adapter, handshake, &client)
        if let connectError {
            return (0, "lockdown 兜底：lockdownd_connect_rsd 失败（\(ffi.sharedDescribe(connectError) ?? "未知")）")
        }
        guard let client else { return (0, "lockdown 兜底：客户端为空") }

        var port: UInt16 = 0
        var ssl = false
        let startError = startService(client, name, &port, &ssl)
        if let startError {
            return (0, "lockdown 兜底：start_service 失败（\(ffi.sharedDescribe(startError) ?? "未知")）")
        }
        if ssl { return (0, "lockdown 兜底：\(name) 要求 SSL，当前实现不支持") }
        if port == 0 { return (0, "lockdown 兜底：start_service 返回端口 0") }
        TraceLog.step("RSD：lockdown 兜底拿到端口 \(port)")
        return (port, "lockdown 兜底：\(name) → 端口 \(port)")
    }

    // MARK: 打开服务流

    public func openStream(port: UInt16) throws -> UnsafeMutableRawPointer {
        guard let adapter else {
            throw IDeviceError(code: -1, subCode: 0, message: "RSD 隧道未就绪")
        }
        guard let connect = symbols.adapterConnect else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 adapter_connect")
        }
        TraceLog.step("RSD：adapter_connect(\(port))")
        var stream: UnsafeMutableRawPointer?
        let error = connect(adapter, port, &stream)
        if let error {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "连接服务端口 \(port) 失败：\(ffi.sharedDescribe(error) ?? "未知")")
        }
        guard let opaque = stream else {
            throw IDeviceError(code: -1, subCode: 0, message: "连接服务端口 \(port) 失败：无返回句柄")
        }
        // v1.0.18：绕过上游 idevice_ffi 的类型 bug。
        //
        // jkcoxson/idevice 的 ffi/src/adapter.rs 里：
        //   adapter_connect 返回 Box<ReadWriteOpaque>，
        //     ReadWriteOpaque 是 #[repr(C)] { inner: Option<Box<dyn ReadWrite>> }，
        //     inner 里装的是 Box::new(StreamHandle)（fat pointer：data_ptr + vtable_ptr）。
        //   adapter_send / adapter_recv / adapter_stream_close 却把同一个指针当成
        //     *mut AdapterStreamHandle（即 StreamHandle 本体）直接 &mut (*handle).0。
        //   两者差了一层装箱，直接把 adapter_connect 的返回值传给 adapter_send
        //   会把 vtable 指针当 Arc 解引用 → 宿主必崩（v1.0.17 已坐实）。
        //
        // Option<Box<dyn ReadWrite>> 用 null data_ptr 作 niche，布局等同 fat pointer，
        // 因此 opaque 偏移 0 的前 8 字节正是 Box<StreamHandle> 的裸指针，
        // 也就是 adapter_send 真正需要的 AdapterStreamHandle*。
        guard let unwrapped = opaque.load(fromByteOffset: 0, as: UnsafeMutableRawPointer?.self) else {
            throw IDeviceError(code: -1, subCode: 0, message: "连接服务端口 \(port) 失败：拆包后句柄为空")
        }
        TraceLog.step("RSD：服务流已打开（拆包 \(String(format: "%p", UInt(bitPattern: opaque))) → \(String(format: "%p", UInt(bitPattern: unwrapped)))）")
        return unwrapped
    }

    public func send(_ data: Data, on stream: UnsafeMutableRawPointer) throws {
        guard let send = symbols.adapterSend else {
            throw IDeviceError(code: -1, subCode: 0, message: "宿主未导出 adapter_send")
        }
        let error = data.withUnsafeBytes { raw -> UnsafeMutablePointer<IdeviceFfiErrorC>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return send(stream, base, UInt(data.count))
        }
        if let error {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "写入定位服务失败：\(ffi.sharedDescribe(error) ?? "未知")")
        }
    }

    /// 关闭服务流。**不释放** adapter / handshake：
    /// Rust 侧对象在失败路径上 Drop 会 unwrap 失败直接 abort 整个宿主进程，
    /// 每次漏两个句柄比闪退划算（同 SelfMadeLocationSimulation 的处理）。
    public func closeStream(_ stream: UnsafeMutableRawPointer?) {
        guard let stream else { return }
        if let close = symbols.adapterStreamClose {
            _ = close(stream)
            TraceLog.step("RSD：服务流已关闭（保留隧道句柄）")
        }
    }

    /// 心跳状态（诊断面板直接展示；nil = 这条路线不需要心跳）
    public var heartbeatSummary: String? { heartbeat?.summary }

    public var isOpen: Bool { adapter != nil && handshake != nil }
}

// MARK: - DeviceLink 实现

/// 走 RSD + com.apple.dt.simulatelocation 的定位链路。
///
/// 线程纪律：idevice.h 明确写了「adapter 与其 stream 必须在同一个线程使用，
/// 句柄不是线程安全的」。建链在后台线程、定时下发在主线程，所以这里把所有
/// adapter 操作都压到一条专用串行队列上（用 async + 信号量，保证真的换到
/// 队列自己的线程，而不是 libdispatch 的 inline 优化）。
public final class RSDLocationLink: DeviceLink {

    public let kind: DeviceLinkKind = .rsd

    private let queue = DispatchQueue(label: "wrappin.rsd.link")
    private var tunnel: RSDTunnel?
    private var stream: UnsafeMutableRawPointer?
    /// v1.0.16：`com.apple.instruments.dtservicehub` 上的 DTX 会话（无直连定位服务时使用）
    private var dtx: DTXSession?

    public init() {}

    public var isConnected: Bool { stream != nil || dtx?.isReady == true }

    // MARK: 串行化

    /// 串行队列结果盒：超时后队列里的那次执行可能还会写回结果，
    /// 所以不能把 `Result` 存在函数栈上（返回后写入会 use-after-free）。
    private final class ResultBox<T> {
        private let lock = NSLock()
        private var value: Result<T, Error>?

        func set(_ result: Result<T, Error>) {
            lock.lock(); value = result; lock.unlock()
        }

        func get() -> Result<T, Error>? {
            lock.lock(); defer { lock.unlock() }
            return value
        }
    }

    /// v1.0.33：`sem.wait()` 以前没有超时，设备不回帧时会把**调用线程**永久挂住。
    /// `clearLocation()` 是在主线程上被 await 的，一旦 DTX 停止帧没回应，
    /// 主线程就冻在「正在恢复真实位置」那一屏再也回不来。
    /// 现在统一带上限：超时直接返回失败，主线程一定能往下走。
    private func perform<T>(_ timeout: TimeInterval = 40,
                            _ body: @escaping () throws -> T) -> Result<T, Error> {
        let box = ResultBox<T>()
        let sem = DispatchSemaphore(value: 0)
        queue.async {
            box.set(Result { try body() })
            sem.signal()
        }
        guard sem.wait(timeout: .now() + timeout) == .success else {
            return .failure(IDeviceError(code: -1,
                                         subCode: 0,
                                         message: "设备 \(Int(timeout)) 秒内没有响应，已放弃等待"))
        }
        return box.get() ?? .failure(IDeviceError(code: -1, subCode: 0, message: "RSD 链路未就绪"))
    }

    // MARK: 连接

    public func connect(pairing: Data, host: String, port: UInt16, hostname: String) throws {
        // host / port 参数在 RSD 路线上没有意义：端口必须靠 mDNS 现查
        try perform { try self.connectOnQueue(pairing: pairing, hostname: hostname) }.get()
    }

    private func connectOnQueue(pairing: Data, hostname: String) throws {
        disconnectOnQueue()

        guard let tunnel = RSDTunnel.open(pairing: pairing, hostname: hostname) else {
            throw IDeviceError(code: -1, subCode: 0,
                               message: "RSD 隧道建立失败\n\(RSDTunnel.lastFailure)")
        }
        self.tunnel = tunnel

        // 路线 1：老设备 / 部分系统直接暴露 com.apple.dt.simulatelocation
        if let directPort = tunnel.port(of: "com.apple.dt.simulatelocation") {
            TraceLog.step("RSD：定位服务端口 \(directPort)（直连）")
            stream = try tunnel.openStream(port: directPort)
            TraceLog.step("RSD：连接完成")
            return
        }

        // 路线 2（v1.0.16）：真机 85 个服务里没有 com.apple.dt.simulatelocation，
        // 但有 com.apple.instruments.dtservicehub（不带 [remoteXPC]）→ 直连 TCP 跑 DTX，
        // 打开 com.apple.instruments.server.services.LocationSimulation 通道。
        // 不再走 startServiceViaLockdown：RPPairing 文件在经典 lockdownd 上必报 BrokenPipe。
        if let hubPort = tunnel.port(of: "com.apple.instruments.dtservicehub") {
            TraceLog.step("RSD：dtservicehub 端口 \(hubPort)（DTX）")
            let session = DTXSession(tunnel: tunnel, symbols: tunnel.symbols)
            do {
                try session.open(port: hubPort)
            } catch {
                session.close()
                throw error
            }
            dtx = session
            TraceLog.step("RSD：连接完成（DTX）")
            return
        }

        var message = "设备既没有 com.apple.dt.simulatelocation，也没有 com.apple.instruments.dtservicehub"
        message += "\n隧道：\(tunnel.endpointText)"
        message += "\n" + tunnel.locationServiceLines().joined(separator: "\n")
        message += "\n完整服务清单见「连接状态」→ 诊断日志（可点复制）"
        throw IDeviceError(code: -1, subCode: 0, message: message)
    }

    // MARK: 下发

    public func setLocation(_ coordinate: SimCoordinate) throws {
        let target = coordinate.deviceCoordinate
        try setLocation(latitude: target.latitude, longitude: target.longitude)
    }

    public func setLocation(latitude: Double, longitude: Double) throws {
        try perform(8) {
            if let dtx = self.dtx {
                try dtx.setLocation(latitude: latitude, longitude: longitude)
            } else {
                let payload = String(format: "%.6f,%.6f", latitude, longitude)
                try self.sendOnQueue(Self.frame(command: 0, payload: payload))
            }
        }.get()
    }

    public func clearLocation() throws {
        // 没连上时静默返回：用户只是想恢复真实位置，不该报错
        guard isConnected else { return }
        // 5 秒够 DTX 停止帧来回；再久就是设备没响应，不能继续卡着主线程
        try perform(5) {
            if let dtx = self.dtx {
                try dtx.stop()
            } else {
                try self.sendOnQueue(Self.frame(command: 1, payload: ""))
            }
        }.get()
    }

    private func sendOnQueue(_ data: Data) throws {
        guard let tunnel, let stream else {
            throw IDeviceError(code: -1, subCode: 0, message: "定位模拟服务未连接")
        }
        try tunnel.send(data, on: stream)
    }

    // MARK: 断开

    public func disconnect() {
        // 收尾只是本地句柄销毁；队列若已经卡死（等设备回帧），
        // 3 秒拿不到锁就不再等，交给进程回收
        _ = perform(3) { self.disconnectOnQueue() }
    }

    private func disconnectOnQueue() {
        dtx?.close()
        dtx = nil
        tunnel?.closeStream(stream)
        stream = nil
        tunnel = nil
    }

    deinit {
        // deinit 里不能再往队列丢任务（会把 self 又留住），直接关流
        dtx?.close()
        tunnel?.closeStream(stream)
    }

    /// `[cmd u32 BE][len u32 BE][payload]`
    private static func frame(command: UInt32, payload: String) -> Data {
        var data = Data()
        var cmd = command.bigEndian
        withUnsafeBytes(of: &cmd) { data.append(contentsOf: $0) }
        let bytes = Array(payload.utf8)
        var length = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(contentsOf: bytes)
        return data
    }
}
