//
//  TunnelController.swift
//  WrapPinLocation
//
//  回环通道管理。
//
//  背景（WrapPin 取证 + Gnoix 源码）：
//  - WrapPin「Standard」版不自带 VPN 扩展，靠 LocalDevVPN / 代理类 App 提供到
//    10.7.0.1 的设备通道；「built-in tunnel」版才有 Packet Tunnel 扩展。
//  - Gnoix 自己带 GnoixLoopbackTunnel（NEPacketTunnelProvider）：在 10.7.0.2 建 utun，
//    把 10.7.0.1/32 的包源目的互换后反射回本机内核，于是 lockdownd(62078) 与
//    remoted(49152) 的真实 TCP 握手可用。
//
//  因此插件优先复用宿主已有的回环扩展：先枚举已安装的 VPN 配置，找 provider 里
//  带 "loopback" 的那个直接启动；找不到再按设置里的 bundle id 新建配置。
//  外部通道（LocalDevVPN / 代理 App）同样可用，只是需要用户自己先连上。
//

import Foundation
import Darwin
import NetworkExtension
import GnoixPluginKit

public enum TunnelState: Equatable {
    case unknown
    case disconnected
    case connecting
    case connected(String)
    case failed(String)

    public var label: String {
        switch self {
        case .unknown: return "未检测"
        case .disconnected: return "通道未连接"
        case .connecting: return "正在连接通道…"
        case .connected(let detail): return "通道就绪（\(detail)）"
        case .failed(let reason): return reason
        }
    }

    public var isReady: Bool {
        if case .connected = self { return true }
        return false
    }
}

@MainActor
public final class TunnelController {

    /// 设备侧 RSD / remoted 端口与 lockdown 端口。
    public static let remotePairingPort: UInt16 = 49_152
    public static let lockdownPort: UInt16 = 62_078
    public static let loopbackHost = "10.7.0.1"

    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging
    private var manager: NETunnelProviderManager?

    public private(set) var state: TunnelState = .unknown

    /// 最近一次通道探测结果（含通道类型 / endpoint / utun）。给「连接状态」页展示。
    public private(set) var channel: LoopbackProbe?

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.preferences = preferences
        self.logger = logger
    }

    // MARK: 检测

    /// 不启动任何东西，只回答「现在能不能真的摸到设备」。
    ///
    /// v1.0.35：整段换成 `LoopbackChannel.probe`，与宿主 Gnoix 1.3.37
    /// `LoopbackVPNManager` 的判定模型对齐 —— 先看 utun 网卡，再实测
    /// 10.7.0.1 的 62078 / 49152，最后才说「哪条路都没通」。
    /// 好处是通道类型能说清楚（回环 VPN / 软路由回流 / 本机自连），
    /// 用户报障时不用再猜「到底连的是什么」。
    ///
    /// 注意：不能只看「有没有 utun 接口」就判定就绪 —— 系统里可能存在别的 VPN
    /// 留下的 utun，接口在、但 10.7.0.1 的端口并不通。所以以实际 TCP 探测为准，
    /// utun 只用来解释「为什么不通」。
    ///
    /// v1.0.24：本类是 @MainActor，而 TCP 探测即使加了超时也是阻塞式的。
    /// 一旦回环通道离线，探测在设备上会等满 timeout，主线程被占住就是「宿主卡死」。
    /// 所以真正的 socket 工作全部丢到 detached 任务里跑，主线程只收结果。
    public func probe() async -> TunnelState {
        let result = await Task.detached(priority: .userInitiated) { () -> LoopbackProbe in
            LoopbackChannel.probe(includeSelfCandidates: false)
        }.value
        apply(result)
        return state
    }

    /// 完整探测：额外试「本机局域网自连 / 127.0.0.1 自连」。
    /// 只在用户主动点「检测」时用（会多花 1~2 秒）。
    public func detailedProbe() async -> LoopbackProbe {
        let result = await Task.detached(priority: .userInitiated) { () -> LoopbackProbe in
            LoopbackChannel.probe(includeSelfCandidates: true)
        }.value
        apply(result)
        TraceLog.step("通道体检：\(result.headline)（\(String(format: "%.2f", result.elapsed))s）")
        return result
    }

    private func apply(_ probe: LoopbackProbe) {
        channel = probe
        if probe.isReady {
            state = .connected(probe.headline)
        } else if let utun = probe.utunAddress {
            state = .failed(probe.advice)
            TraceLog.step("通道：\(probe.headline)｜\(utun)")
        } else {
            state = .disconnected
            TraceLog.step("通道：\(probe.headline)")
        }
    }

    /// 确保通道可用：已就绪直接返回；否则尝试启动宿主回环扩展。
    public func ensureReady() async -> TunnelState {
        // ① 宿主「回环 VPN」/ 软路由已经在转发 —— 直接用，绝不再自建隧道。
        //    v1.0.35：以前这里先探 mDNS，会把「回环已通」误判成「无需通道」，
        //    然后 RSD 走 10.7.0.1:<port> 时又要重新摸一遍；顺序换过来更贴近宿主语义。
        let first = await probe()
        // v1.0.39：只有「10.7.x 虚拟网卡真的在」才算通道就绪。
        // 真机日志（20261222_115637）里 10.7.0.1:62078 显示可连、utun 却是空的 ——
        // 那是别的代理软件在 TUN 上合成 SYN-ACK，握手是假的，真正拨号才回 RST。
        // 这种情况下必须继续往下走（拉起宿主回环扩展），而不是直接返回「已就绪」。
        if first.isReady && first.hasLoopbackInterface { return first }
        if first.isReady && !first.hasLoopbackInterface {
            TraceLog.step("通道：\(first.headline) 但没有 10.7.x 网卡，疑似假接受 —— 尝试拉起宿主回环扩展")
        }

        // ② iOS 17+ 的 RSD 路线不一定要 VPN：设备在局域网里广播
        //    _remotepairing._tcp，命中并且端口真能连就不用折腾扩展。
        let peers = await Task.detached(priority: .userInitiated) {
            RemotePairingBrowser.discover()
        }.value
        if let first = peers.first {
            // v1.0.23：广播存在 ≠ 能连。回环扩展离线时设备仍会广播（常只给 ::1），
            // 这里必须真探一次端口，否则会把「没开回环 App」误判成就绪，
            // 一路跌到经典 lockdown 分支去调 lockdownd_connect 而闪退。
            // v1.0.24：探测丢到 detached，别在主线程等 socket。
            let peerHost = first.host
            let peerPort = first.port
            let loopbackHost = Self.loopbackHost
            let reach = await Task.detached(priority: .userInitiated) { () -> (Bool, Bool) in
                let loopbackOK = LinkProbe.canConnect(host: loopbackHost, port: peerPort, timeout: 0.6).ok
                if loopbackOK { return (true, false) }
                let directOK = LinkProbe.canConnect(host: peerHost, port: peerPort, timeout: 0.6).ok
                return (false, directOK)
            }.value
            if reach.0 || reach.1 {
                state = .connected("remotepairing \(first.port) 已广播，无需回环通道")
                logger.log("[WrapPin] 命中设备广播：\(first.display)", level: .info, tag: "tunnel")
                return state
            }
            logger.log("[WrapPin] 命中广播但端口不可连（\(first.display)），继续尝试回环扩展",
                       level: .warn, tag: "tunnel")
        }

        state = .connecting
        do {
            let manager = try await loadOrCreateManager()
            try await start(manager)
            // 扩展启动到 utun 生效有延迟，最多等 8 秒
            for _ in 0..<16 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let after = await probe()
                if after.isReady {
                    logger.log("[WrapPin] 回环通道已就绪：\(after.label)", level: .info, tag: "tunnel")
                    return after
                }
            }
            state = .failed("通道启动后仍未连通，请检查 VPN 配置是否被系统拒绝")
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            logger.log("[WrapPin] 通道启动失败：\(state.label)", level: .error, tag: "tunnel")
        }
        return state
    }

    public func stopBuiltInTunnel() async {
        // 注意：?? 的右操作数是 @autoclosure，里面不能 await，必须分开写
        var resolved = manager
        if resolved == nil {
            resolved = (try? await NETunnelProviderManager.loadAllFromPreferences())?.first
        }
        guard let resolved else { return }
        resolved.connection.stopVPNTunnel()
        state = .disconnected
    }

    // MARK: NETunnelProviderManager

    private var preferredProviderBundleID: String? {
        let configured = preferences.string(forKey: "wrappin.tunnel.providerBundleID")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let configured, !configured.isEmpty { return configured }
        // v1.0.35：直接去宿主的 PlugIns 里翻 —— 宿主的回环扩展 bundle id
        // 不一定是 <宿主>.loopbacktunnel（可能带 App 后缀），翻目录最准。
        if let bundled = Self.bundledLoopbackExtensionID() { return bundled }
        // 兜底：从宿主 bundle id 推导：<host>.loopbacktunnel
        if let host = Bundle.main.bundleIdentifier {
            return host + ".loopbacktunnel"
        }
        return nil
    }

    /// 在宿主的 PlugIns 目录里找内置回环扩展（packet-tunnel 且 id 含 loopback）的真实 bundle id。
    static func bundledLoopbackExtensionID() -> String? {
        guard let dir = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: dir,
                                                                      includingPropertiesForKeys: nil)
        else { return nil }
        for url in items where url.pathExtension == "appex" {
            guard let bundle = Bundle(url: url) else { continue }
            let identifier = bundle.bundleIdentifier ?? ""
            let point = (bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])?["NSExtensionPointIdentifier"] as? String
            if point == "com.apple.networkextension.packet-tunnel",
               identifier.lowercased().contains("loopback") {
                return identifier
            }
        }
        return nil
    }

    private func loadOrCreateManager() async throws -> NETunnelProviderManager {
        if let manager { return manager }

        let existing = try await NETunnelProviderManager.loadAllFromPreferences()
        // 1. 已存在带 loopback 字样的配置：直接复用（宿主/其它插件建的都算）
        if let found = existing.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier?.lowercased().contains("loopback") == true }) {
            manager = found
            return found
        }
        // 2. 已存在完全匹配的配置
        if let target = preferredProviderBundleID,
           let found = existing.first(where: { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == target }) {
            manager = found
            return found
        }

        guard let bundleID = preferredProviderBundleID else {
            throw NSError(domain: "WrapPinLocation", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "宿主 bundle id 不可用，无法定位回环扩展"])
        }

        let manager = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = bundleID
        proto.serverAddress = Self.loopbackHost
        proto.providerConfiguration = ["host": Self.loopbackHost]
        manager.protocolConfiguration = proto
        manager.localizedDescription = "模拟定位 · 回环通道"
        manager.isEnabled = true
        try await manager.saveToPreferences()
        // 保存后必须重新 load，否则 connection 为空
        try await manager.loadFromPreferences()
        self.manager = manager
        return manager
    }

    private func start(_ manager: NETunnelProviderManager) async throws {
        if manager.connection.status == .connected || manager.connection.status == .connecting { return }
        try manager.connection.startVPNTunnel()
    }

    // MARK: utun 探测

    /// 枚举本机 utun 接口地址，判断是否已有回环/代理类通道在线。
    public static func activeUtunAddress() -> String? { UtunScanner.activeUtunAddress() }
}

// MARK: - utun 枚举（非隔离）

/// `TunnelController` 是 @MainActor，它的静态成员不能在 detached 任务里访问；
/// 而通道探测必须跑在后台线程，所以把这段纯 POSIX 逻辑单独放到非隔离类型里。
public enum UtunScanner {

    /// 枚举本机 utun 接口地址，判断是否已有回环/代理类通道在线。
    public static func activeUtunAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("utun"), let addr = current.pointee.ifa_addr else { continue }
            guard addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                     &buffer, socklen_t(buffer.count),
                                     nil, 0, NI_NUMERICHOST)
            if result == 0 {
                let ip = String(cString: buffer)
                if !ip.isEmpty { return "\(name) \(ip)" }
            }
        }
        return nil
    }
}
