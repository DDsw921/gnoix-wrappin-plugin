//
//  TunnelController.swift
//  WrapPinLocation
//
//  v1.0.43：把「宿主回环 VPN 的 10.7.0.1」重新放回候选列表（只当地址用）。
//
//  为什么回滚上一版的判断（同一份真机日志 20261222_141257 里的历史段落）：
//    · 12:05:53 / 12:06:35 / 12:37:37 三次，走 10.7.0.1:52748 建隧道**成功**：
//      服务 85 个 → DTX 六步握手完成 → LocationSimulation 通道就绪 → 坐标写入成功；
//    · 同一天 14:10 / 14:12（v1.0.42 已经把这条路删掉）连 127.0.0.1:52748 与
//      192.168.80.128:52748 都是「TCP 接受后立刻 RST」。
//  结论：iOS 的 remotepairingd 不接受「本机回环自连」，只有经过 TUN 的那条才通。
//  所以 v1.0.42「整层是假的」这个判断是错的 —— 真正假的只有 62078 那个端口的
//  SYN-ACK，RSD 端口是好的。
//
//  但「拉起宿主扩展 / 管 VPN / 检测虚拟网卡」这套东西仍然是无效的（插件是动态库，
//  带不了 Packet Tunnel 扩展），那部分不再恢复；这里只保留一个地址常量。
//  地址顺序：10.7.0.1（宿主开了回环 VPN 才有）→ 127.0.0.1 → 设备自己的局域网地址。
//

import Foundation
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
        case .disconnected: return "未连接"
        case .connecting: return "正在连接…"
        case .connected(let detail): return "就绪（\(detail)）"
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

    /// 设备侧 RSD / remoted 端口。
    public static let remotePairingPort: UInt16 = 49_152
    public static let lockdownPort: UInt16 = 62_078

    /// 自连地址：设备就是本机，直连 127.0.0.1 是理论最短路径。
    public static let selfHost = "127.0.0.1"

    /// 宿主回环 VPN（LocalDevVPN / utun）的网关地址。
    ///
    /// 真机上 iOS 的 remotepairingd **不接受**从 127.0.0.1 自连（TCP 接受后立刻 RST），
    /// 只有这条 TUN 上的地址能真正建起 RSD 隧道。宿主没开 VPN 时这里不可达，
    /// 预检会超时并自动跳到后面的候选 —— 所以它只是一个「先试试」的地址，不是闸门。
    public static let loopbackGateway = "10.7.0.1"

    private let preferences: GnoixPreferencesProviding
    private let logger: GnoixLogging

    public private(set) var state: TunnelState = .unknown

    public init(preferences: GnoixPreferencesProviding, logger: GnoixLogging) {
        self.preferences = preferences
        self.logger = logger
    }

    // MARK: 检测

    /// 探一次本机 49152。**只用来解释问题，不作为前置闸门。**
    ///
    /// 49152 是 remoted 的固定端口，没连开发者服务时本来就是拒绝连接的；
    /// 真正要连的是 mDNS 广播里那个动态端口（RSDTunnel 自己去找）。
    /// 所以这里不通也不代表不能模拟定位 —— v1.0.41 之前把它当闸门，
    /// 结果「隧道合成 SYN-ACK → 误判就绪 → 建链失败」和「真的没监听 → 直接中止」
    /// 两种误判同时存在，反而把真实原因藏起来了。
    public func probe() async -> TunnelState {
        let result = await Task.detached(priority: .userInitiated) { () -> (Bool, Bool, String) in
            // 先看宿主回环 VPN 在不在（RSD 走这条路才通），再看纯回环。
            let gateway = LinkProbe.canConnect(host: TunnelController.loopbackGateway,
                                               port: 49_152, timeout: 0.6)
            let loop = LinkProbe.canConnect(host: "127.0.0.1", port: 49_152, timeout: 0.4)
            return (gateway.ok, loop.ok, "\(gateway.reason) | \(loop.reason)")
        }.value

        if result.0 {
            state = .connected("宿主回环 VPN 可连（\(TunnelController.loopbackGateway)）")
        } else if result.1 {
            state = .connected("直连本机 127.0.0.1:49152 可连")
        } else {
            state = .disconnected
        }
        logger.log("[WrapPin] 本机探测：\(result.2)", level: .info, tag: "tunnel")
        return state
    }

    /// 现在没有「通道」需要准备：直接放行，让 RSD 用真实错误说话。
    public func ensureReady() async -> TunnelState {
        state = .connected("直连本机 127.0.0.1")
        return state
    }

    // MARK: 回环 VPN 网关探测（提示面板用）

    /// 只探宿主回环 VPN 的网关 `10.7.0.1`，不掺 127.0.0.1 —— 目的是回答
    /// 「用户到底有没有把宿主那个「回环 VPN · LocalDevVPN」开关打开」。
    ///
    /// 62078 是 Lockdown 通道（宿主在这个口上监听），49152 是 remoted 的固定口；
    /// 两个都不通基本就是开关没开（或隧道还没握手完）。任一可连即认为网关活着。
    public struct LoopbackGatewayProbe: Equatable, Sendable {
        /// 62078 是否可连
        public let lockdownOK: Bool
        /// 49152 是否可连
        public let rsdOK: Bool
        /// 逐端口失败原因，写进日志/面板
        public let reason: String

        public var reachable: Bool { lockdownOK || rsdOK }

        /// 面板里显示的一行中文。
        public var headline: String {
            if reachable {
                return "网关 \(TunnelController.loopbackGateway) 可连（62078 \(lockdownOK ? "通" : "不通") · 49152 \(rsdOK ? "通" : "不通")）"
            }
            return "网关 \(TunnelController.loopbackGateway) 不可连：\(reason)"
        }
    }

    /// 探一次回环 VPN 网关。默认两个端口各 0.6s，最坏 1.2s，调用方在后台线程。
    public func probeLoopbackGateway(timeout: TimeInterval = 0.6) async -> LoopbackGatewayProbe {
        let gateway = TunnelController.loopbackGateway
        let lockdownPort = TunnelController.lockdownPort
        let rsdPort = TunnelController.remotePairingPort
        return await Task.detached(priority: .userInitiated) {
            let lockdown = LinkProbe.canConnect(host: gateway, port: lockdownPort, timeout: timeout)
            let rsd = LinkProbe.canConnect(host: gateway, port: rsdPort, timeout: timeout)
            return LoopbackGatewayProbe(lockdownOK: lockdown.ok,
                                        rsdOK: rsd.ok,
                                        reason: "62078 \(lockdown.reason)；49152 \(rsd.reason)")
        }.value
    }
}
