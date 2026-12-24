//
//  LoopbackVPN.swift
//  WrapPinLocation
//
//  v1.0.46：识别宿主（Gnoix ≥1.3.40）的「回环 VPN / LocalDevVPN」有没有真的连上。
//
//  为什么只能自己探：
//    · 宿主的插件上下文 GnoixModuleContext 在 1.3.37 与 1.3.40 **逐字节相同**，
//      只注入 preferences / theme / storage / network / logger，
//      没有任何「回环通道状态」查询接口 —— 插件拿不到宿主 UI 上那个开关的真相。
//    · 宿主自己也是这么干的：LoopbackVPNManager.isHostPortReachable(host:ports:)
//      默认探 10.7.0.1 的 [62078, 49152]；BuiltInLoopbackVPNManager 把
//      NETunnelProviderManager 的 serverAddress 设成 10.7.0.1，网段 10.7.0.1 → 10.7.0.2。
//  所以插件的识别手段就是同一套（v1.0.47 起顺序改成「先端口、后网卡」）：
//    ① 在 10.7.0.1 上探端口（v1.0.48 起端口集合与宿主的 rsdPorts 对齐，见 probePorts()）；
//    ② getifaddrs 看有没有 10.7.x 的 IPv4 落在某个网卡上（只作展示）。
//  端口通 → 隧道真的活着；只有地址 → 隧道建了但还没握手完；都没 → 开关没开。
//  为什么不拿网卡地址当闸门：NEPacketTunnelProvider 的 utun 属于 provider 扩展进程，
//  主 App 的 getifaddrs 未必看得到（真机诊断 20261224_140825 就是这样）。
//
//  v1.0.48：宿主的两条回环通道要分开看（读 LoopbackVPNManager 得到的结论）
//    · Lockdown 通道 = 10.7.0.1:**62078**。宿主字段 loopbackLockdownReachable
//      = isHostPortReachable(host: "10.7.0.1", ports: [62078])。
//      LocationSimulation 正是用它（idevice_tcp_provider_new(10.7.0.1:62078, 配对文件)）。
//    · RSD 通道 = 10.7.0.1:(49152 ∪ 所有 mDNS 已发现的动态端口)。宿主字段
//      loopbackRSDReachable，内部 `var rsdPorts: [Int] = [49152]` 再并入
//      RemotePairingPortDiscoverer.shared.allDiscoveredPorts；RemotePairing 凭证
//      「必须经 10.7.0.1 回环才可用」。
//    真机诊断里通的是 10.7.0.1:**52748**（RSD 漂移口），不是 49152 —— v1.0.47 只探
//    [62078, 49152] 会漏掉它，从而误报「VPN 没开」。v1.0.48 把 62078 排第一，
//    后面接 49152 + mDNS 缓存里的动态端口，与宿主判定完全一致。
//
//  注意：这只回答「宿主回环 VPN 通不通」，不保证 IDevice.framework 有足够符号。
//  后者由 IDeviceFFI.capabilityReport() 单独报告（见 v1.0.40 起宿主的精简版问题）。
//

import Foundation
import Darwin

/// 一次回环 VPN 探测的结果快照。
public struct LoopbackVPNStatus: Equatable, Sendable {

    /// 单个端口的探测结果。
    public struct PortProbe: Equatable, Sendable {
        public let port: UInt16
        public let ok: Bool
        public let reason: String
        /// 这个端口属于哪条通道（Lockdown / RSD 固定 / RSD 动态）
        public let channel: String
    }

    public enum Phase: String {
        /// 网卡里没有 10.7.x，且所有端口都不通：开关没开，或隧道没起来
        case off
        /// 地址下发了，但端口都连不上：隧道起来了但没握手完
        case addressOnly
        /// 至少一个端口可连：隧道真的通了
        case reachable
    }

    public let phase: Phase
    /// 命中的 10.7.x 地址（通常是 10.7.0.1）
    public let address: String?
    /// 承载该地址的网卡名（通常是 utunN）
    public let interface: String?
    /// 命中的监听端口（reachable 时非空）
    public let port: UInt16?
    /// 逐端口探测的原始理由，供诊断日志使用
    public let probes: [PortProbe]

    public var isActive: Bool { phase != .off }

    /// Lockdown 通道（62078）是否可连 —— 定位模拟真正依赖的就是它。
    public var lockdownReady: Bool { probes.first { $0.port == LoopbackVPN.lockdownPort }?.ok ?? false }

    /// RSD 通道（49152 或动态口）是否可连 —— 服务枚举 / DTX 依赖它。
    public var rsdReady: Bool {
        probes.contains { $0.port != LoopbackVPN.lockdownPort && $0.ok }
    }

    /// 给状态卡片 / 诊断日志看的一行中文。
    public var label: String {
        switch phase {
        case .off:
            return "宿主回环 VPN：未连接（\(LoopbackVPN.gateway) 的 \(Self.portText) 都不通，网卡里也没有 10.7.x）"
        case .addressOnly:
            return "宿主回环 VPN：已下发 \(address ?? LoopbackVPN.gateway)（\(interface ?? "?")），但 \(Self.portText) 都连不上（隧道可能还没握手完）"
        case .reachable:
            let hitPort = port.map(String.init) ?? "?"
            let hitChannel = LoopbackVPN.channelName(for: port ?? 0)
            let extra = channelFlags
            if let iface = interface {
                return "宿主回环 VPN：已连接（\(address ?? LoopbackVPN.gateway) @ \(iface)，\(hitPort)（\(hitChannel)）可连\(extra)）"
            }
            // 网卡地址不可见但网关端口通：provider 扩展的 utun 主进程未必看得到，照样算通。
            return "宿主回环 VPN：已连接（\(LoopbackVPN.gateway) 的 \(hitPort)（\(hitChannel)）可连\(extra)；网卡里看不到 10.7.x，属正常）"
        }
    }

    /// 两条通道各自通不通的补充说明。
    ///
    /// 62078（Lockdown）与 RSD 是两回事：只通 62078 能写坐标但枚举不了服务；
    /// 只通 RSD 能枚举服务但定位模拟会失败。诊断里必须点明是哪一条。
    private var channelFlags: String {
        if lockdownReady && rsdReady { return "，Lockdown/RSD 双通道" }
        if lockdownReady { return "，仅 Lockdown（62078）通，RSD 没起来：能写坐标，服务枚举会失败" }
        if rsdReady { return "，仅 RSD 通，Lockdown（62078）没起来：定位模拟会失败" }
        return ""
    }

    /// 探测明细（每行一个端口，带通道名）。
    public var detailLines: [String] {
        probes.map { "  · \($0.port)（\($0.channel)）：\($0.reason)" }
    }

    private static var portText: String {
        let ports = LoopbackVPN.probePorts()
        let head = ports.prefix(3).map(String.init).joined(separator: " / ")
        return ports.count > 3 ? "\(head) 等 \(ports.count) 个端口" : head
    }
}

public enum LoopbackVPN {

    /// 宿主回环 VPN 的网关地址（宿主 BuiltInLoopbackVPNManager 的 serverAddress）。
    public static let gateway = "10.7.0.1"

    /// 宿主回环 VPN 的地址前缀。宿主网段固定 10.7.0.1 → 10.7.0.2。
    public static let addressPrefix = "10.7."

    /// Lockdown 通道端口。宿主自己在这个口上监听，插件也走它做定位模拟。
    public static let lockdownPort: UInt16 = 62_078

    /// RSD（remoted）的固定端口。
    public static let rsdPort: UInt16 = 49_152

    /// 基础端口集合（不含 mDNS 动态端口）。
    public static let hostPorts: [UInt16] = [lockdownPort, rsdPort]

    /// 实际要探的端口列表，与宿主 `rsdPorts` 的构造方式对齐：
    /// `[62078]` + `[49152]` ∪ `RemotePairingPortDiscoverer.allDiscoveredPorts`。
    ///
    /// 62078 排第一：它是定位模拟真正用的 Lockdown 通道，也是宿主
    /// `loopbackLockdownReachable` 的判定依据；剩下的都算 RSD 通道。
    /// mDNS 缓存为空时（还没扫过广播）就只剩两个固定端口，行为等同 v1.0.47。
    public static func probePorts() -> [UInt16] {
        var ports: [UInt16] = [lockdownPort]
        var candidates: [UInt16] = [rsdPort]
        candidates.append(contentsOf: RemotePairingBrowser.cachedPorts())
        for port in candidates where port != 0 && !ports.contains(port) {
            ports.append(port)
        }
        return ports
    }

    /// 端口 → 通道名（诊断日志里用）。
    public static func channelName(for port: UInt16) -> String {
        if port == lockdownPort { return "Lockdown" }
        if port == rsdPort { return "RSD 固定口" }
        return "RSD 动态口"
    }

    /// 同步探测（调用方在后台线程）。
    ///
    /// v1.0.47 改了判定顺序 —— **先探端口，再看网卡**。
    /// 真机诊断 20261224_140825 里出现过「宿主 UI 显示已连接、插件报未连接」：
    /// NEPacketTunnelProvider 的 utun 属于 provider 扩展，主 App 进程的 getifaddrs
    /// 未必能看到那个 10.7.x 地址。所以「网卡里有没有 10.7.x」只能当展示信息，
    /// 不能当闸门 —— 宿主自己的 isHostPortReachable 也是纯端口探测。
    ///
    /// v1.0.48：端口集合改为 `probePorts()`（62078 + 49152 + mDNS 动态口），
    /// 并按顺序探测、命中即停，避免动态口多时拖慢诊断。
    ///
    /// - Parameter timeout: 单个端口的 connect 超时。默认 0.6s；全部不通时最坏
    ///   0.6 × 端口数，调用方都在后台线程，且通常 2~3 个端口。
    public static func inspect(timeout: TimeInterval = 0.6) -> LoopbackVPNStatus {
        let ports = probePorts()

        // ① 先直接探网关端口，不依赖网卡地址是否可见。
        var probes: [LoopbackVPNStatus.PortProbe] = []
        var hit: UInt16?
        for port in ports {
            let result = LinkProbe.canConnect(host: gateway, port: port, timeout: timeout)
            probes.append(.init(port: port, ok: result.ok, reason: result.reason,
                                channel: channelName(for: port)))
            if result.ok, hit == nil { hit = port }
        }

        // ② 再看网卡上有没有 10.7.x（只用于展示 + 区分「有地址但还没握手完」）。
        let found = ipv4Addresses(matching: addressPrefix).first

        if let hit = hit {
            return LoopbackVPNStatus(
                phase: .reachable,
                address: found?.address ?? gateway,
                interface: found?.interface,
                port: hit,
                probes: probes
            )
        }
        if let found = found {
            return LoopbackVPNStatus(
                phase: .addressOnly,
                address: found.address,
                interface: found.interface,
                port: nil,
                probes: probes
            )
        }
        return LoopbackVPNStatus(phase: .off, address: nil, interface: nil, port: nil, probes: probes)
    }

    /// 枚举所有 IPv4 地址，返回以指定前缀开头的那些（含网卡名）。
    public static func ipv4Addresses(matching prefix: String) -> [(address: String, interface: String)] {
        var result: [(address: String, interface: String)] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return result }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let size = socklen_t(buffer.count)
            guard getnameinfo(addr, socklen_t(MemoryLayout<sockaddr_in>.size),
                              &buffer, size, nil, 0, NI_NUMERICHOST) == 0 else { continue }

            let text = String(cString: buffer)
            guard text.hasPrefix(prefix) else { continue }
            let name = current.pointee.ifa_name.map { String(cString: $0) } ?? "?"
            result.append((text, name))
        }
        return result
    }
}
