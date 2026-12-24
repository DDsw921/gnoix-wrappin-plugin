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
//    ① 在 10.7.0.1 上探 62078（宿主监听口）与 49152（remoted 固定口）；
//    ② getifaddrs 看有没有 10.7.x 的 IPv4 落在某个网卡上（只作展示）。
//  端口通 → 隧道真的活着；只有地址 → 隧道建了但还没握手完；都没 → 开关没开。
//  为什么不拿网卡地址当闸门：NEPacketTunnelProvider 的 utun 属于 provider 扩展进程，
//  主 App 的 getifaddrs 未必看得到（真机诊断 20261224_140825 就是这样）。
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
    }

    public enum Phase: String {
        /// 网卡里没有 10.7.x：开关没开，或隧道没起来
        case off
        /// 地址下发了，但两个端口都连不上：隧道起来了但没握手完
        case addressOnly
        /// 地址 + 至少一个端口可连：隧道真的通了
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

    /// 给状态卡片 / 诊断日志看的一行中文。
    public var label: String {
        switch phase {
        case .off:
            return "宿主回环 VPN：未连接（10.7.0.1 的 \(Self.portText) 都不通，网卡里也没有 10.7.x）"
        case .addressOnly:
            return "宿主回环 VPN：已下发 \(address ?? LoopbackVPN.gateway)（\(interface ?? "?")），但 \(Self.portText) 都连不上（隧道可能还没握手完）"
        case .reachable:
            let hitPort = port.map(String.init) ?? "?"
            if let iface = interface {
                return "宿主回环 VPN：已连接（\(address ?? LoopbackVPN.gateway) @ \(iface)，\(hitPort) 可连）"
            }
            // 网卡地址不可见但网关端口通：provider 扩展的 utun 主进程未必看得到，照样算通。
            return "宿主回环 VPN：已连接（\(LoopbackVPN.gateway) 的 \(hitPort) 可连；网卡里看不到 10.7.x，属正常）"
        }
    }

    /// 探测明细（每行一个端口）。
    public var detailLines: [String] {
        probes.map { "  · \($0.port)：\($0.reason)" }
    }

    private static var portText: String {
        LoopbackVPN.hostPorts.map(String.init).joined(separator: " / ")
    }
}

public enum LoopbackVPN {

    /// 宿主回环 VPN 的网关地址（宿主 BuiltInLoopbackVPNManager 的 serverAddress）。
    public static let gateway = "10.7.0.1"

    /// 宿主回环 VPN 的地址前缀。宿主网段固定 10.7.0.1 → 10.7.0.2。
    public static let addressPrefix = "10.7."

    /// 要探的端口：62078 是宿主自己监听的（isHostPortReachable 也探它），
    /// 49152 是 remoted 的固定口（没连开发者服务时本来就拒绝连接，仅作参考）。
    public static let hostPorts: [UInt16] = [62_078, 49_152]

    /// 同步探测（调用方在后台线程）。
    ///
    /// v1.0.47 改了判定顺序 —— **先探端口，再看网卡**。
    /// 真机诊断 20261224_140825 里出现过「宿主 UI 显示已连接、插件报未连接」：
    /// NEPacketTunnelProvider 的 utun 属于 provider 扩展，主 App 进程的 getifaddrs
    /// 未必能看到那个 10.7.x 地址。所以「网卡里有没有 10.7.x」只能当展示信息，
    /// 不能当闸门 —— 宿主自己的 isHostPortReachable 也是纯端口探测。
    ///
    /// - Parameter timeout: 单个端口的 connect 超时。默认 0.6s，两个端口最坏 1.2s。
    public static func inspect(timeout: TimeInterval = 0.6) -> LoopbackVPNStatus {
        // ① 先直接探网关端口，不依赖网卡地址是否可见。
        var probes: [LoopbackVPNStatus.PortProbe] = []
        var hit: UInt16?
        for port in hostPorts {
            let result = LinkProbe.canConnect(host: gateway, port: port, timeout: timeout)
            probes.append(.init(port: port, ok: result.ok, reason: result.reason))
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
        if let found {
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
