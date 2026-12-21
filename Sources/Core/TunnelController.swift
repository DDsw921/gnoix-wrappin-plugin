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

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.preferences = preferences
        self.logger = logger
    }

    // MARK: 检测

    /// 不启动任何东西，只回答「现在能不能真的摸到设备」。
    ///
    /// 注意：不能只看「有没有 utun 接口」就判定就绪 —— 系统里可能存在别的 VPN
    /// 留下的 utun，接口在、但 10.7.0.1 的端口并不通。所以这里以实际 TCP 探测为准，
    /// utun 只用来解释「为什么不通」。
    ///
    /// v1.0.24：本类是 @MainActor，而 TCP 探测即使加了超时也是阻塞式的。
    /// 一旦回环通道离线，探测在设备上会等满 timeout，主线程被占住就是「宿主卡死」。
    /// 所以真正的 socket 工作全部丢到 detached 任务里跑，主线程只收结果。
    public func probe() async -> TunnelState {
        // 这些常量属于 @MainActor 类型，必须先在这里取出来，
        // detached 闭包里再访问静态成员会被并发检查拦下。
        let host = Self.loopbackHost
        let remotePort = Self.remotePairingPort
        let lockdownPort = Self.lockdownPort
        let snapshot = await Task.detached(priority: .userInitiated) { () -> (Bool, Bool, String?) in
            let remote = LinkProbe.canConnect(host: host, port: remotePort, timeout: 0.6)
            if remote.ok { return (true, false, nil) }
            let lockdown = LinkProbe.canConnect(host: host, port: lockdownPort, timeout: 0.6)
            if lockdown.ok { return (false, true, nil) }
            return (false, false, UtunScanner.activeUtunAddress())
        }.value

        let (remoteOK, lockdownOK, utun) = snapshot
        if remoteOK {
            state = .connected("10.7.0.1:\(Self.remotePairingPort) 可达")
            return state
        }
        if lockdownOK {
            state = .connected("10.7.0.1:\(Self.lockdownPort) 可达")
            return state
        }
        if let utun {
            state = .failed("有 utun（\(utun)），但 10.7.0.1 的 49152 与 62078 都不通，回环扩展可能没在转发")
            return state
        }
        state = .disconnected
        return state
    }

    /// 确保通道可用：已就绪直接返回；否则尝试启动宿主回环扩展。
    public func ensureReady() async -> TunnelState {
        // iOS 17+ 的 RSD 路线根本不需要 VPN：设备自己在局域网里广播
        // _remotepairing._tcp，127.0.0.1 直连即可。先探一次 mDNS，
        // 命中就不用折腾隧道（也就不用申请 VPN 权限）。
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

        let current = await probe()
        if current.isReady { return current }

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
        // 未显式配置时，从宿主 bundle id 推导：<host>.loopbacktunnel
        if let host = Bundle.main.bundleIdentifier {
            return host + ".loopbacktunnel"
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
