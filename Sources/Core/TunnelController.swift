//
//  TunnelController.swift
//  WrapPinLocation
//
//  v1.0.41：整条「宿主回环 VPN」方案删掉。
//
//  为什么删（真机日志 20261222_115637 / 123755 两次实测）：
//    · 10.7.0.1:62078 显示「可连」，同一份日志里 127.0.0.1:62078 却是拒绝连接 ——
//      那个 SYN-ACK 是 TUN 合成的假接受，真拨号才回 RST，所以「通道已打通」是假的；
//    · 设备广播的 RSD 端口（52748 / 61847 / 49152）在 10.7.0.1 上全是死端口；
//    · 插件是动态库，带不了 Packet Tunnel 扩展，拉起宿主的 .appex 也拿不到 10.7.x 网卡。
//  也就是说：这条路上每一层都在骗我们，用户看到的就是「一直卡着建立」。
//
//  现在的做法：插件和 iPhone 本来就是同一台机器，直接连 127.0.0.1:<mDNS 广播端口>。
//  这里只保留「本机端口探测」这一件小事，不再碰 NETunnelProviderManager / utun。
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

    /// 自连地址：设备就是本机，不需要任何 VPN 就能连回自己。
    public static let selfHost = "127.0.0.1"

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
        let reach = await Task.detached(priority: .userInitiated) { () -> (Bool, String) in
            let result = LinkProbe.canConnect(host: "127.0.0.1", port: 49_152, timeout: 0.4)
            return (result.ok, result.reason)
        }.value

        state = reach.0
            ? .connected("直连本机 127.0.0.1:49152 可连")
            : .disconnected
        logger.log("[WrapPin] 本机探测：\(reach.1)", level: .info, tag: "tunnel")
        return state
    }

    /// 现在没有「通道」需要准备：直接放行，让 RSD 用真实错误说话。
    public func ensureReady() async -> TunnelState {
        state = .connected("直连本机 127.0.0.1")
        return state
    }
}
